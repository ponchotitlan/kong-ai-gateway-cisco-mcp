package com.cisco.demo.keycloak.duo;

import jakarta.ws.rs.GET;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.QueryParam;
import jakarta.ws.rs.core.MediaType;
import jakarta.ws.rs.core.Response;
import jakarta.ws.rs.core.UriBuilder;
import java.net.URI;
import java.util.Map;
import org.jboss.logging.Logger;
import org.keycloak.models.KeycloakSession;

/** The REST resource behind /realms/{realm}/duo-callback. See {@link DuoCallbackProvider}. */
@Path("/")
public class DuoCallbackResource {

    private static final Logger LOG = Logger.getLogger(DuoCallbackResource.class);

    private final KeycloakSession session;

    DuoCallbackResource(KeycloakSession session) {
        this.session = session;
    }

    @GET
    public Response callback(@QueryParam("state") String state,
                             @QueryParam("duo_code") String duoCode,
                             @QueryParam("error") String error) {
        if (state == null || state.isBlank()) {
            return plain(Response.Status.BAD_REQUEST, "Missing state.");
        }
        // remove = single use: a replayed callback finds nothing.
        Map<String, String> found = session.singleUseObjects().remove(DuoCallbackProvider.KEY_PREFIX + state);
        if (found == null || found.get(DuoCallbackProvider.KEY_ACTION_URL) == null) {
            LOG.warn("Duo callback with an unknown or already used state");
            return plain(Response.Status.BAD_REQUEST,
                    "This login has expired or was already used. Go back to your application and start the login again.");
        }
        UriBuilder target = UriBuilder.fromUri(URI.create(found.get(DuoCallbackProvider.KEY_ACTION_URL))).queryParam("state", state);
        if (duoCode != null) {
            target.queryParam("duo_code", duoCode);
        } else if (error != null) {
            target.queryParam("error", error);
        }
        return Response.seeOther(target.build()).build();
    }

    private static Response plain(Response.Status status, String body) {
        return Response.status(status).type(MediaType.TEXT_PLAIN_TYPE).entity(body).build();
    }
}
