package com.cisco.demo.keycloak.duo;

import java.util.List;
import org.keycloak.Config;
import org.keycloak.authentication.Authenticator;
import org.keycloak.authentication.AuthenticatorFactory;
import org.keycloak.models.AuthenticationExecutionModel.Requirement;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.provider.ProviderConfigProperty;

public class DuoUniversalAuthenticatorFactory implements AuthenticatorFactory {

    public static final String ID = "duo-universal-mfa";

    private static final Requirement[] REQUIREMENTS = {Requirement.REQUIRED, Requirement.DISABLED};

    @Override
    public String getId() {
        return ID;
    }

    @Override
    public String getDisplayType() {
        return "Duo Universal Prompt (MFA)";
    }

    @Override
    public String getReferenceCategory() {
        return "mfa";
    }

    @Override
    public String getHelpText() {
        return "Sends the user to the Duo Universal Prompt and only continues when Duo allows. "
                + "Configured with DUO_CLIENT_ID, DUO_CLIENT_SECRET and DUO_API_HOST in the Keycloak environment.";
    }

    @Override
    public boolean isConfigurable() {
        return false;
    }

    @Override
    public List<ProviderConfigProperty> getConfigProperties() {
        return List.of();
    }

    @Override
    public Requirement[] getRequirementChoices() {
        return REQUIREMENTS;
    }

    @Override
    public boolean isUserSetupAllowed() {
        return false;
    }

    @Override
    public Authenticator create(KeycloakSession session) {
        return new DuoUniversalAuthenticator();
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
