#!/usr/bin/env bash
# Creates or updates everything enjazi-core runs on in Azure. Safe to re-run:
# each resource is created only if it is missing, and the container app's
# configuration is applied again from the values below.
#
# Needs the az CLI, logged in (az login), and in the environment:
#   PG_ADMIN_PASSWORD  letters, digits and hyphens, 16 or more characters, not
#                      starting with a hyphen. Pass the same one every run:
#                      the server is set to it, and every app on it uses it.
#   IMAGE              the image to run. Required on the first run, when the
#                      container app does not exist. Later runs keep the image
#                      that is running, which the deploy workflow sets.
#   CLERK_AUTHORITY    the Clerk instance's Frontend API URL, e.g.
#                      https://example-1.clerk.accounts.dev. The API takes the
#                      keys that sign session tokens from it.
#   ADMIN_EMAIL        optional; the account Bootstrap:AdminEmail makes an
#                      admin on its first sign-in.
#   GUEST_SIGNING_KEY  optional; base64, 32 or more bytes (openssl rand
#                      -base64 48). Signs guest tokens (ADR-0017). Without it
#                      guest mode is off. Pass it on every run once set: the
#                      configuration below replaces the app's secrets and
#                      environment, so a run without it removes it.
#   CLERK_SECRET_KEY   optional; the Clerk instance's secret key (sk_...).
#                      Deletes the Clerk user when someone deletes their
#                      account (ADR-0019). Without it that answers 503. Pass
#                      it on every run once set, as GUEST_SIGNING_KEY.
#   CUSTOM_DOMAIN      optional; a bare host name such as app.example.com. The
#                      API then accepts sign-ins from https://<it> as well.
#                      Binding the name to the app is done by hand, after the
#                      DNS records exist. Pass it on every run once set.
#
# docs/deploy.md gives the order this fits into.
set -euo pipefail

LOCATION=centralindia
RESOURCE_GROUP=enjazi-core-rg            # also in .github/workflows/deploy.yml
PG_SERVER=enjazi-core-db                 # globally unique: <name>.postgres.database.azure.com
PG_ADMIN_USER=enjaziadmin                # the server's administrator login
PG_DATABASE=enjazi_core
# Must be a standard environment, not Express: Express has no custom domains.
CONTAINERAPPS_ENV=enjazi-core-cae
APP_NAME=enjazi-app                      # also in .github/workflows/deploy.yml

: "${PG_ADMIN_PASSWORD:?set PG_ADMIN_PASSWORD}"
# Letters, digits and hyphens need no quoting in the connection string or the
# YAML below. A leading hyphen would be read by az as an option. Upper, lower
# and digits meet Azure's complexity rule.
if ! [[ "$PG_ADMIN_PASSWORD" =~ ^[A-Za-z0-9][A-Za-z0-9-]{15,}$ ]]; then
  echo "PG_ADMIN_PASSWORD must be 16 or more letters, digits and hyphens, not starting with a hyphen" >&2
  exit 1
fi
ADMIN_EMAIL="${ADMIN_EMAIL:-}"
GUEST_SIGNING_KEY="${GUEST_SIGNING_KEY:-}"
CLERK_SECRET_KEY="${CLERK_SECRET_KEY:-}"
: "${CLERK_AUTHORITY:?set CLERK_AUTHORITY, e.g. https://example-1.clerk.accounts.dev}"
CUSTOM_DOMAIN="${CUSTOM_DOMAIN:-}"
# It is compared character for character with the token's azp claim, which is
# an origin in lower case, so no scheme, path, port or capitals.
if [ -n "$CUSTOM_DOMAIN" ] && ! [[ "$CUSTOM_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
  echo "CUSTOM_DOMAIN must be a lower case host name only, e.g. app.example.com" >&2
  exit 1
fi

echo "-- CLI extension and resource providers"
az extension add --name containerapp --upgrade --only-show-errors
for namespace in Microsoft.App Microsoft.OperationalInsights Microsoft.DBforPostgreSQL; do
  az provider register --namespace "$namespace" --wait
done

# Checked before anything slow is created, so a missing IMAGE fails at once.
app_exists=false
if az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" -o none 2>/dev/null; then
  app_exists=true
  IMAGE="${IMAGE:-$(az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" \
    --query 'properties.template.containers[0].image' -o tsv)}"
fi
: "${IMAGE:?set IMAGE, e.g. ghcr.io/mofadel26/enjazi-core:<commit sha>}"

echo "-- resource group $RESOURCE_GROUP"
# Only when missing: create fails on an existing group in another location, and
# a group's location does not have to match its resources'.
if ! az group show --name "$RESOURCE_GROUP" -o none 2>/dev/null; then
  az group create --name "$RESOURCE_GROUP" --location "$LOCATION" -o none
fi

echo "-- PostgreSQL server $PG_SERVER"
if az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER" -o none 2>/dev/null; then
  az postgres flexible-server update -g "$RESOURCE_GROUP" -n "$PG_SERVER" \
    --admin-password "$PG_ADMIN_PASSWORD" -o none
else
  # Public access with no firewall rule yet; the rule below admits Azure
  # services only.
  az postgres flexible-server create -g "$RESOURCE_GROUP" -n "$PG_SERVER" \
    --location "$LOCATION" \
    --version 16 --tier Burstable --sku-name Standard_B1ms --storage-size 32 \
    --high-availability Disabled \
    --admin-user "$PG_ADMIN_USER" --admin-password "$PG_ADMIN_PASSWORD" \
    --public-access None --yes -o none
fi

# On by default; set so the requirement is stated here and not assumed.
az postgres flexible-server parameter set -g "$RESOURCE_GROUP" --server-name "$PG_SERVER" \
  --name require_secure_transport --value on -o none

# 0.0.0.0 to 0.0.0.0 is Azure's notation for "any Azure service", which is how
# the container app reaches the server: its outbound address is not fixed.
az postgres flexible-server firewall-rule create -g "$RESOURCE_GROUP" --server-name "$PG_SERVER" \
  --name AllowAzureServices --start-ip-address 0.0.0.0 --end-ip-address 0.0.0.0 -o none

if ! az postgres flexible-server db show -g "$RESOURCE_GROUP" --server-name "$PG_SERVER" \
    --name "$PG_DATABASE" -o none 2>/dev/null; then
  az postgres flexible-server db create -g "$RESOURCE_GROUP" --server-name "$PG_SERVER" \
    --name "$PG_DATABASE" -o none
fi

PG_HOST=$(az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER" \
  --query fullyQualifiedDomainName -o tsv)
# VerifyFull: encrypted, and the server certificate is checked against the
# system CA store and the host name.
CONNECTION="Host=$PG_HOST;Port=5432;Database=$PG_DATABASE;Username=$PG_ADMIN_USER;Password=$PG_ADMIN_PASSWORD;SSL Mode=VerifyFull"

echo "-- Container Apps environment $CONTAINERAPPS_ENV"
if ! az containerapp env show -g "$RESOURCE_GROUP" -n "$CONTAINERAPPS_ENV" -o none 2>/dev/null; then
  az containerapp env create -g "$RESOURCE_GROUP" -n "$CONTAINERAPPS_ENV" \
    --location "$LOCATION" --logs-destination log-analytics \
    --environment-mode WorkloadProfiles -o none
fi
ENV_ID=$(az containerapp env show -g "$RESOURCE_GROUP" -n "$CONTAINERAPPS_ENV" --query id -o tsv)
# Azure can migrate an existing environment to Express by itself, so this is
# checked on every run and not only when the environment is created. Read with
# a pinned API version: the one the containerapp extension uses has no
# environmentMode.
env_mode=$(az resource show --ids "$ENV_ID" --api-version 2026-07-01 \
  --query properties.environmentMode -o tsv)
if [ "$env_mode" = Express ]; then
  echo "$CONTAINERAPPS_ENV is an Express environment, which has no custom domains. Use a standard one (docs/deploy.md)." >&2
  exit 1
fi
# The app's URL is its name under the environment's domain, known before the
# app exists. Clerk puts the origin in each token's azp claim and the API
# accepts only the origins listed here.
APP_ORIGIN="https://$APP_NAME.$(az containerapp env show -g "$RESOURCE_GROUP" -n "$CONTAINERAPPS_ENV" \
  --query properties.defaultDomain -o tsv)"

echo "-- container app $APP_NAME"

domain_env=""
if [ -n "$CUSTOM_DOMAIN" ]; then
  domain_env="
          - name: Clerk__AuthorizedParties__1
            value: \"https://$CUSTOM_DOMAIN\""
fi

admin_env=""
if [ -n "$ADMIN_EMAIL" ]; then
  admin_env="
          - name: Bootstrap__AdminEmail
            value: \"$ADMIN_EMAIL\""
fi

guest_secret=""
guest_env=""
if [ -n "$GUEST_SIGNING_KEY" ]; then
  guest_secret="
      - name: guest-signing-key
        value: \"$GUEST_SIGNING_KEY\""
  guest_env="
          - name: Guest__SigningKey
            secretRef: guest-signing-key"
fi

clerk_secret=""
clerk_env=""
if [ -n "$CLERK_SECRET_KEY" ]; then
  clerk_secret="
      - name: clerk-secret-key
        value: \"$CLERK_SECRET_KEY\""
  clerk_env="
          - name: Clerk__SecretKey
            secretRef: clerk-secret-key"
fi

# The spec holds the connection string, so it is private and deleted on exit.
spec=$(mktemp)
chmod 600 "$spec"
trap 'rm -f "$spec"' EXIT

# Probes: startup and readiness call /healthz, which checks the database.
# Liveness only checks the port is open, so a database outage takes the
# replica out of rotation instead of restarting it over and over. Container
# Apps caps failureThreshold at 10, so the startup window, which covers
# migrations and a cold database, is 10s + 10 x 10s.
cat > "$spec" <<YAML
location: $LOCATION
name: $APP_NAME
properties:
  managedEnvironmentId: $ENV_ID
  configuration:
    activeRevisionsMode: Single
    ingress:
      external: true
      targetPort: 8080
      transport: auto
      allowInsecure: false
    secrets:
      - name: db-connection
        value: "$CONNECTION"$guest_secret$clerk_secret
  template:
    containers:
      - name: $APP_NAME
        image: $IMAGE
        resources:
          cpu: 0.5
          memory: 1Gi
        env:
          - name: ConnectionStrings__Default
            secretRef: db-connection
          - name: ASPNETCORE_HTTPS_PORT
            value: "443"
          - name: Clerk__Authority
            value: "$CLERK_AUTHORITY"
          - name: Clerk__AuthorizedParties__0
            value: "$APP_ORIGIN"$domain_env$admin_env$guest_env$clerk_env
        probes:
          - type: Startup
            httpGet:
              path: /healthz
              port: 8080
            initialDelaySeconds: 10
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 10
          - type: Readiness
            httpGet:
              path: /healthz
              port: 8080
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 3
          - type: Liveness
            tcpSocket:
              port: 8080
            periodSeconds: 10
            failureThreshold: 3
    scale:
      minReplicas: 0
      maxReplicas: 1
YAML

if $app_exists; then
  az containerapp update -g "$RESOURCE_GROUP" -n "$APP_NAME" --yaml "$spec" -o none
else
  az containerapp create -g "$RESOURCE_GROUP" -n "$APP_NAME" --yaml "$spec" -o none
fi

echo "-- done"
echo "https://$(az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" \
  --query properties.configuration.ingress.fqdn -o tsv)"
if [ -n "$CUSTOM_DOMAIN" ]; then
  # The value of the asuid TXT record that proves the domain is ours.
  echo "domain verification ID: $(az containerapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" \
    --query properties.customDomainVerificationId -o tsv)"
  echo "if $CUSTOM_DOMAIN is not bound yet, see \"Custom domain\" in docs/deploy.md"
fi
