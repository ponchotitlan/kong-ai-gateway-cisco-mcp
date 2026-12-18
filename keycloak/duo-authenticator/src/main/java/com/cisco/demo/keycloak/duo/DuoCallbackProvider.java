package com.cisco.demo.keycloak.duo;

import java.util.Map;
import org.keycloak.Config;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.services.resource.RealmResourceProvider;
import org.keycloak.services.resource.RealmResourceProviderFactory;

/**
 * GET /realms/{realm}/duo-callback - the redirect URI Duo sends the browser back to.
 *
 * Why it exists: the Duo SDK puts redirect_uri into the authorize URL without
 * percent-encoding it. Keycloak's own login-step URL carries a query string
 * (client_id, execution, ...), which then leaks into Duo's query and gets the
 * request rejected ("client_id: Not a valid string"). So Duo gets this
 * query-free URL instead, and this endpoint forwards the answer to the real
 * login step.
 *
 * Not an open redirect: the target is looked up by Duo's "state", a random
 * value this server stored (single use, short lived) when it sent the user to
 * Duo. Nothing in the request chooses where we redirect.
 */
public class DuoCallbackProvider implements RealmResourceProvider, RealmResourceProviderFactory {

    static final String ID = "duo-callback";
    static final String KEY_PREFIX = "duo.callback.";
    static final String KEY_ACTION_URL = "action";
    /** Longer than the login timeout is pointless; the auth session itself expires first. */
    static final long LIFESPAN_SECONDS = 600;

    private final KeycloakSession session;

    public DuoCallbackProvider() {
        this.session = null;
    }

    private DuoCallbackProvider(KeycloakSession session) {
        this.session = session;
    }

    /** Called by the authenticator just before it sends the user to Duo. */
    static void remember(KeycloakSession session, String state, String actionUrl) {
        session.singleUseObjects().put(KEY_PREFIX + state, LIFESPAN_SECONDS, Map.of(KEY_ACTION_URL, actionUrl));
    }

    // --- RealmResourceProvider / factory plumbing ---------------------------

    @Override
    public Object getResource() {
        return new DuoCallbackResource(session);
    }

    @Override
    public RealmResourceProvider create(KeycloakSession session) {
        return new DuoCallbackProvider(session);
    }

    @Override
    public String getId() {
        return ID;
    }

    @Override
    public void init(Config.Scope config) {
    }

    @Override
    public void postInit(KeycloakSessionFactory factory) {
    }

    @Override
    public void close() {
    }
}
