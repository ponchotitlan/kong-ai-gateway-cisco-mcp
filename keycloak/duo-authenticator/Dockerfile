# Keycloak with the Duo Universal Prompt authenticator built in.
#   docker compose build keycloak
# Stage 1 compiles the authenticator (Maven, Duo's SDK from Maven Central);
# stage 2 is the stock Keycloak image plus that one jar.
FROM mirror.gcr.io/maven:3.9-eclipse-temurin-21 AS build
WORKDIR /src
COPY pom.xml .
RUN mvn -q -B dependency:go-offline
COPY src ./src
RUN mvn -q -B package -DskipTests

FROM quay.io/keycloak/keycloak:26.4.5
COPY --from=build /src/target/duo-authenticator.jar /opt/keycloak/providers/duo-authenticator.jar
# Build-time options must match what docker-compose.yml sets at run time.
ENV KC_DB=postgres KC_HEALTH_ENABLED=true
RUN /opt/keycloak/bin/kc.sh build
