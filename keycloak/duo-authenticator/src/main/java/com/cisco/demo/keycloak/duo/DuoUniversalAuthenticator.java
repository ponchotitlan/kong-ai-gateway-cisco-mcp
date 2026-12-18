package com.cisco.demo.keycloak.duo;

import com.duosecurity.Client;
import com.duosecurity.exception.DuoException;
import com.duosecurity.model.Token;
import jakarta.ws.rs.core.MultivaluedMap;
import jakarta.ws.rs.core.Response;
import jakarta.ws.rs.core.UriBuilder;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import org.jboss.logging.Logger;
import org.keycloak.authentication.AuthenticationFlowContext;
import org.keycloak.authentication.AuthenticationFlowError;
import org.keycloak.authentication.Authenticator;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.sessions.AuthenticationSessionModel;

/**
 * Second step of the browser login: after the password, send the browser to the
 * Duo Universal Prompt, then verify Duo's signed answer.
 *
 * Fails closed: any problem (Duo unreachable, denied, wrong user, bad state,
 * missing configuration) ends the login. There is no bypass and no "fail open".
 *
 * On success it records a user session note, {@link #NOTE_AMR}. A token mapper
 * turns that note into the "amr" claim, which Kong requires. The note is set
 * here and nowhere else, so the claim proves Duo ran for that session.
 */
public class DuoUniversalAuthenticator implements Authenticator {

    private static final Logger LOG = Logger.getLogger(DuoUniversalAuthenticator.class);

    /** Session note read by the "amr" token mapper (JSON array). */
    static final String NOTE_AMR = "duo_amr";
    static final String NOTE_AUTH_TIME = "duo_auth_time";
    private static final String AMR_VALUE = "[\"pwd\",\"duo\"]";

    private static final String NOTE_STATE = "duo.state";
    private static final String NOTE_NONCE = "duo.nonce";
    private static final String NOTE_REDIRECT = "duo.redirect_uri";

    @Override
    public void authenticate(AuthenticationFlowContext context) {
        handle(context);
    }

    @Override
    public void action(AuthenticationFlowContext context) {
        handle(context);
    }

    private void handle(AuthenticationFlowContext context) {
        UserModel user = context.getUser();
        DuoSettings settings;
        try {
            settings = DuoSettings.fromEnv();
        } catch (RuntimeException e) {
            LOG.error("Duo configuration is invalid: " + e.getMessage());
            fail(context, user, "duo_misconfigured", "Two-step verification is not available. Contact your administrator.");
            return;
        }
        if (user == null || settings == null) {
            LOG.error("Duo is not configured (DUO_CLIENT_ID / DUO_CLIENT_SECRET / DUO_API_HOST); refusing the login");
            fail(context, user, "duo_misconfigured", "Two-step verification is not available. Contact your administrator.");
            return;
        }

        MultivaluedMap<String, String> query = context.getHttpRequest().getUri().getQueryParameters();
        String duoCode = query.getFirst("duo_code");
        if (query.getFirst("error") != null) {
            LOG.warnf("Duo returned an error for %s: %s", user.getUsername(), query.getFirst("error"));
            fail(context, user, "duo_error", "Two-step verification with Duo was not completed.");
        } else if (duoCode == null) {
            startDuo(context, user, settings);
        } else {
            finishDuo(context, user, settings, duoCode, query.getFirst("state"));
        }
    }

    private void startDuo(AuthenticationFlowContext context, UserModel user, DuoSettings settings) {
        AuthenticationSessionModel authSession = context.getAuthenticationSession();
        try {
            // Duo sends the browser back to /realms/{realm}/duo-callback, which
            // forwards to this very login step (the action URL). Duo must not get
            // the action URL itself: its query string breaks Duo's request.
            URI actionUrl = context.getActionUrl(context.generateAccessCode());
            String redirectUri = callbackUrl(actionUrl);
            Client client = newClient(settings, redirectUri);
            if (!Boolean.TRUE.equals(client.healthCheck().wasSuccess())) {
                throw new DuoException("Duo health check failed");
            }
            String state = client.generateState();
            String nonce = client.generateState();
            authSession.setAuthNote(NOTE_STATE, state);
            authSession.setAuthNote(NOTE_NONCE, nonce);
            authSession.setAuthNote(NOTE_REDIRECT, redirectUri);
            DuoCallbackProvider.remember(context.getSession(), state, actionUrl.toString());

            String authUrl = client.createAuthUrl(
                    new com.duosecurity.AuthUrlOptions.Builder(user.getUsername(), state)
                            .setNonce(nonce)
                            .setDisplayUsername(user.getUsername())
                            .build());
            context.getEvent().detail("duo_step", "redirect");
            context.challenge(Response.seeOther(URI.create(authUrl)).build());
        } catch (DuoException | RuntimeException e) {
            LOG.errorf("Cannot start Duo for %s: %s", user.getUsername(), e.getMessage());
            fail(context, user, "duo_unavailable", "Two-step verification is unavailable right now. Try again later.");
        }
    }

    private void finishDuo(AuthenticationFlowContext context, UserModel user, DuoSettings settings,
                           String duoCode, String returnedState) {
        AuthenticationSessionModel authSession = context.getAuthenticationSession();
        String expectedState = authSession.getAuthNote(NOTE_STATE);
        String nonce = authSession.getAuthNote(NOTE_NONCE);
        String redirectUri = authSession.getAuthNote(NOTE_REDIRECT);
        // Single use: a replayed callback finds no state.
        authSession.removeAuthNote(NOTE_STATE);
        authSession.removeAuthNote(NOTE_NONCE);
        authSession.removeAuthNote(NOTE_REDIRECT);

        if (expectedState == null || redirectUri == null || !constantTimeEquals(expectedState, returnedState)) {
            LOG.warnf("Duo callback for %s has a missing or wrong state", user.getUsername());
            fail(context, user, "duo_bad_state", "Two-step verification with Duo was not completed.");
            return;
        }
        try {
            Client client = newClient(settings, redirectUri);
            // The SDK checks signature, issuer, audience, expiry, nonce and that
            // preferred_username equals the username we pass.
            Token token = client.exchangeAuthorizationCodeFor2FAResult(duoCode, user.getUsername(), nonce);
            String result = token.getAuth_result() == null ? null : token.getAuth_result().getResult();
            if (!"allow".equals(result)) {
                LOG.infof("Duo did not allow %s: %s", user.getUsername(),
                        token.getAuth_result() == null ? "no result" : token.getAuth_result().getStatus_msg());
                fail(context, user, "duo_denied", "Two-step verification with Duo was denied.");
                return;
            }
            if (token.getPreferred_username() == null
                    || !user.getUsername().equalsIgnoreCase(token.getPreferred_username())) {
                LOG.warnf("Duo approved a different user (%s) than the one logging in (%s)",
                        token.getPreferred_username(), user.getUsername());
                fail(context, user, "duo_user_mismatch", "Two-step verification with Duo was not completed.");
                return;
            }
            authSession.setUserSessionNote(NOTE_AMR, AMR_VALUE);
            authSession.setUserSessionNote(NOTE_AUTH_TIME, String.valueOf(System.currentTimeMillis() / 1000));
            context.getEvent().detail("duo_result", "allow");
            context.success();
        } catch (DuoException | RuntimeException e) {
            LOG.errorf("Duo verification failed for %s: %s", user.getUsername(), e.getMessage());
            fail(context, user, "duo_unavailable", "Two-step verification is unavailable right now. Try again later.");
        }
    }

    /** http://host/realms/kong/login-actions/authenticate?... -> http://host/realms/kong/duo-callback */
    private static String callbackUrl(URI actionUrl) {
        String path = actionUrl.getPath();
        int i = path.indexOf("/login-actions/");
        if (i < 0) {
            throw new IllegalStateException("Unexpected login step URL");
        }
        return UriBuilder.fromUri(actionUrl).replaceQuery(null).replacePath(path.substring(0, i) + "/" + DuoCallbackProvider.ID).build().toString();
    }

    private static Client newClient(DuoSettings s, String redirectUri) throws DuoException {
        Client.Builder builder = new Client.Builder(s.clientId(), s.clientSecret(), s.apiHost(), redirectUri)
                .appendUserAgentInfo("keycloak-duo-authenticator/1.0");
        if (!s.caCerts().isEmpty()) {
            builder.setCACerts(s.caCerts().toArray(new String[0]));
        }
        return builder.build();
    }

    private static boolean constantTimeEquals(String a, String b) {
        return b != null && MessageDigest.isEqual(
                a.getBytes(StandardCharsets.UTF_8), b.getBytes(StandardCharsets.UTF_8));
    }

    private static void fail(AuthenticationFlowContext context, UserModel user, String detail, String message) {
        context.getEvent().detail("duo_result", detail);
        if (user != null) {
            context.getEvent().user(user);
        }
        Response page = context.form().setError(message).createErrorPage(Response.Status.FORBIDDEN);
        context.failure(AuthenticationFlowError.ACCESS_DENIED, page);
    }

    @Override
    public boolean requiresUser() {
        return true;
    }

    @Override
    public boolean configuredFor(KeycloakSession session, RealmModel realm, UserModel user) {
        return true;
    }

    @Override
    public void setRequiredActions(KeycloakSession session, RealmModel realm, UserModel user) {
        // Enrolment happens inside Duo's own prompt.
    }

    @Override
    public void close() {
    }
}
