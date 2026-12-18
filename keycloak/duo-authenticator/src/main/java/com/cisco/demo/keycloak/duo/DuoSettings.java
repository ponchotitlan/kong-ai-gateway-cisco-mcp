package com.cisco.demo.keycloak.duo;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

/**
 * Duo Web SDK application settings, read from the environment so the client
 * secret never lands in Keycloak's database or in an exported realm.
 *
 *   DUO_CLIENT_ID, DUO_CLIENT_SECRET, DUO_API_HOST   (required)
 *   DUO_CA_FILE   PEM bundle to trust for api-*.duosecurity.com. Needed behind
 *                 a TLS-inspecting proxy; it replaces the SDK's built-in
 *                 pinned Duo CAs. Unset = the SDK's pinned Duo CAs.
 */
record DuoSettings(String clientId, String clientSecret, String apiHost, List<String> caCerts) {

    static DuoSettings fromEnv() {
        String id = env("DUO_CLIENT_ID");
        String secret = env("DUO_CLIENT_SECRET");
        String host = env("DUO_API_HOST");
        if (id == null || secret == null || host == null) {
            return null;
        }
        // Accept a pasted https:// prefix or trailing slash.
        host = host.replaceFirst("^https?://", "").replaceFirst("/+$", "");
        return new DuoSettings(id, secret, host, readCaFile(env("DUO_CA_FILE")));
    }

    private static String env(String name) {
        String v = System.getenv(name);
        return v == null || v.isBlank() ? null : v.trim();
    }

    /** Splits a PEM bundle into one string per certificate. */
    private static List<String> readCaFile(String path) {
        if (path == null) {
            return List.of();
        }
        try {
            String pem = Files.readString(Path.of(path), StandardCharsets.UTF_8);
            List<String> certs = new ArrayList<>();
            String end = "-----END CERTIFICATE-----";
            int from = 0;
            int idx;
            while ((idx = pem.indexOf(end, from)) >= 0) {
                int begin = pem.indexOf("-----BEGIN CERTIFICATE-----", from);
                if (begin < 0 || begin > idx) {
                    break;
                }
                certs.add(pem.substring(begin, idx + end.length()) + "\n");
                from = idx + end.length();
            }
            if (certs.isEmpty()) {
                throw new IllegalStateException("DUO_CA_FILE " + path + " has no PEM certificate");
            }
            return certs;
        } catch (IOException e) {
            throw new IllegalStateException("Cannot read DUO_CA_FILE " + path, e);
        }
    }
}
