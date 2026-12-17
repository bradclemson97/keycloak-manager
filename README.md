# Keycloak Manager

A Spring Boot microservice for managing users in a Keycloak IAM server. Provides REST endpoints for creating, retrieving, and deleting Keycloak users, resetting user passwords, and rolling back user creation as part of a distributed Saga workflow.

## Prerequisites

- Java 17 or later (Maven is provided by the wrapper, `./mvnw`)
- A running Keycloak 26 instance (default: `http://localhost:9000`). For local development, start it with `docker compose up -d` in `user-management-infra`, which also runs this service in Docker as `km`.

## Configuration

The service is configured via `application.yml`. All values can be overridden with environment variables.

| Environment Variable         | Default                      | Description                                      |
|------------------------------|------------------------------|--------------------------------------------------|
| `KEYCLOAK_AUTH_URL`          | `http://localhost:9000`               | Keycloak server URL (used by admin client)       |
| `KEYCLOAK_ISSUER_URI`        | `http://localhost:9000/realms/system` | JWT issuer URI for incoming Bearer token validation |
| `KEYCLOAK_REALM`             | `system`                              | Keycloak realm name                              |
| `KEYCLOAK_MANAGER_CLIENT`    | `system-manager-service`              | Client ID used to authenticate with Keycloak Admin API |
| `KEYCLOAK_MANAGER_SECRET`    | `gFdj5TMLFvvscCs5tVoFH6HrhjWrOAZE` (local development only) | Client secret for the above client. Must match the secret of the `system-manager-service` client in Keycloak. |
| `USER_MANAGER_URL`           | `http://localhost:8080`               | Base URL of the downstream User Manager service  |

The service runs on port **8210**.

## Security

All endpoints except `/actuator/health`, `/v1/docs`, `/v1/docs/**`, `/v1/api-docs`, `/v1/api-docs/**`, and `/swagger-ui/**` require a valid Bearer JWT issued by the configured Keycloak realm (`KEYCLOAK_ISSUER_URI`).

The service does not use the `security-library`. It has its own `SecurityFilterChain` with `oauth2ResourceServer(jwt)` configured directly, so the incoming user JWT is validated by Spring Security before any Keycloak admin operations are performed.

The service itself authenticates to the Keycloak Admin REST API separately using the OAuth2 client credentials grant (`KEYCLOAK_MANAGER_CLIENT` / `KEYCLOAK_MANAGER_SECRET`). These are two independent auth flows.

## Keycloak Prerequisites

Before this service can accept requests or create users, the Keycloak realm must be configured:

1. **Unmanaged user attributes set to "Only administrators can write"** (Realm settings > General). This service stores `systemUserId`, `capabilities` and `systemRoles` as user attributes, and Keycloak 24+ silently drops undeclared attributes otherwise.
2. **`system-manager-service` client**: confidential, service accounts only (no standard or direct-access flows). Its service account needs the `realm-management` roles `manage-users`, `manage-realm` and `manage-clients` (`manage-clients` is needed to create the protocol mappers on startup), plus the `kc-admin-api` client scope as a **Default** scope, without which Keycloak 26.8 answers Admin API calls with 401. The client secret must match `KEYCLOAK_MANAGER_SECRET`.
3. **`system-users` group**: all users created via `POST /v1/user` are added to this group. The group must exist or user creation fails with a Keycloak 500 error.

For local development, `user-management-infra/scripts/setup-local-keycloak.sh` configures all of this. Step-by-step instructions are in the User Management Service README, sections 9.1–9.3.

## Running the Service

* **Build the project**:
    ```bash
    ./mvnw clean package
    ```
* **Run locally**:
    ```bash
    ./mvnw spring-boot:run
    ```
* **Stop running**:
    ```bash
    lsof -ti :8210 | xargs kill -9
    ```

Or with environment overrides:

```bash
KEYCLOAK_AUTH_URL=http://localhost:9000 KEYCLOAK_REALM=myrealm ./mvnw spring-boot:run
```

When running from the IDE or `./mvnw`, stop the `km` container first (`docker stop km`): both use port 8210.

Health check: `GET /actuator/health` (unauthenticated; used by the Docker Compose healthcheck).

**Docker image:** `docker build -t keycloak-manager .` The runtime image is `eclipse-temurin:21-jre-alpine` (amd64 and arm64) and runs as a non-root user.

## Startup Behaviour

On startup, `RealmSetupService` runs a `@PostConstruct` hook that creates two `oidc-usermodel-attribute-mapper` protocol mappers in the configured Keycloak realm (idempotent — skipped if they already exist):

| Mapper name | User attribute | Claim in access token | Multivalued |
|---|---|---|---|
| `capabilities` | `capabilities` | `capabilities` | yes |
| `systemRoles` | `systemRoles` | `systemRoles` | yes |

If the realm or client isn't set up yet when the service starts, these calls fail (404 before the realm exists, 401 for a wrong secret or missing `kc-admin-api` scope, 403 without `manage-clients`), but the service still starts. Fix the Keycloak configuration, then restart the service (`docker restart km`).

These mappers allow Keycloak to embed the user's assigned permissions directly into signed JWTs. The `access-control-manager` writes to these Keycloak user attributes whenever a user's role assignment changes (via `PUT /v1/user/{systemUserId}/permissions`), so consuming services can read permissions from the token without a per-request ACM call.

## API

Base path: `/v1/user`

Interactive API documentation is available via Swagger UI at `http://localhost:8210/v1/docs` when the service is running.

### POST `/v1/user`

Creates a new user in Keycloak and assigns them to the `system-users` group. A passphrase is generated and returned — this is the only time it is available.

**Request body:**

```json
{
  "systemUserId": "550e8400-e29b-41d4-a716-446655440000",
  "firstName": "Jane",
  "middleName": "A.",
  "lastName": "Doe",
  "email": "jane.doe@example.com"
}
```

**Response `201 Created`:**

```json
{
  "systemUserId": "550e8400-e29b-41d4-a716-446655440000",
  "password": "apple-mango-granite-beyond"
}
```

---

### GET `/v1/user/{email}`

Retrieves a user's details from Keycloak by their email address.

**Response `200 OK`:**

```json
{
  "keycloakId": "f47ac10b-58cc-4372-a567-0e02b2c3d479",
  "username": "jane.doe@example.com",
  "email": "jane.doe@example.com",
  "firstName": "Jane",
  "lastName": "Doe",
  "emailVerified": true,
  "enabled": true
}
```

---

### PUT `/v1/user/{email}/password`

Generates a new passphrase and sets it on the user's Keycloak account.

**Response `200 OK`:**

```json
{
  "password": "river-jacket-spiral-motion"
}
```

---

### DELETE `/v1/user/rollback/{email}`

Deletes a user from Keycloak. Intended for use as a Saga compensation step to roll back a prior `POST /v1/user` call.

**Response `200 OK`** (empty body)

---

### PUT `/v1/user/{systemUserId}/permissions`

Writes `capabilities` and `systemRoles` as Keycloak user attributes for the given user, so the next issued JWT will carry those claims. Called automatically by the Access Control Manager after every role change — not intended for direct use.

**Request body:**

```json
{
  "capabilities": ["Create users", "Search and View users"],
  "systemRoles": ["User Administration"]
}
```

**Response `204 No Content`** (empty body)

---

## Password Generation

Passwords are generated as hyphen-separated English passphrases (e.g. `apple-mango-granite-beyond`). The generation rules are:

- Minimum total length: **17 characters**
- Minimum number of words: **3**
- Minimum length per word: **4 characters**
- Default number of words: **4**
- No duplicate words (case-insensitive)
- Up to **5** generation attempts before giving up

The word list is loaded from `src/main/resources/data/english-words.json` at startup. Word lookup uses a binary search over a pre-sorted index for efficient random selection.

## Error Responses

All error responses use the following structure:

```json
{
  "message": "Validation failed",
  "errors": {
    "email": ["must be a well-formed email address"]
  }
}
```

| Status | Cause                                      |
|--------|--------------------------------------------|
| `400`  | Invalid request body or path variable      |
| `404`  | User not found in Keycloak                 |
| `409`  | User already exists in Keycloak            |
| `503`  | Could not communicate with Keycloak        |
| `500`  | Unexpected server error                    |

## Running Tests

```bash
mvn test
```

Tests use JUnit 5 and Mockito. No running Keycloak instance is required.
