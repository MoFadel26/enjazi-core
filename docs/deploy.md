# Deploy

Production is one container on Azure Container Apps, in front of Azure
Database for PostgreSQL Flexible Server 16. The container serves the API,
the chat hub at `/hubs/rooms` and the built React app from one origin
(ADR-0008). ADR-0014 records the decisions; ADR-0015 covers sign-in.

- `Dockerfile` builds the image: Node builds the app, the .NET SDK publishes
  the API, and the app goes into the API's `wwwroot`. It listens on 8080 as a
  non-root user.
- `.github/workflows/deploy.yml` runs on every push to `main`: API tests,
  browser tests, frontend typecheck and lint, then pushes
  `ghcr.io/mofadel26/enjazi-core:<commit sha>` and points the container app
  at it. A pull request into `main` runs the same tests and checks, and stops
  there.
- `infra/deploy.sh` creates or updates the Azure resources. It is safe to
  run again. Region and names are variables at its top; the resource group
  and app name are repeated in the workflow and must match.
- Pending migrations are applied when the container starts.
- `/healthz` answers 200 when the database answers, 503 when not.

## Configuration

Every setting the container reads comes from its environment. Nothing secret
is in `appsettings*.json` or in the image.

| Variable | Set by | Value |
|---|---|---|
| `ConnectionStrings__Default` | `infra/deploy.sh`, as the Container Apps secret `db-connection` | Npgsql connection string with `SSL Mode=VerifyFull` |
| `Clerk__Authority` | `infra/deploy.sh`, from `CLERK_AUTHORITY` | Clerk Frontend API URL. Session tokens are checked against its signing keys |
| `Clerk__AuthorizedParties__0` | `infra/deploy.sh` | `https://<app>.<environment domain>`, an origin whose tokens are accepted |
| `Clerk__AuthorizedParties__1` | `infra/deploy.sh`, from `CUSTOM_DOMAIN`, only if set | `https://<custom domain>`, the other accepted origin |
| `Bootstrap__AdminEmail` | `infra/deploy.sh`, from `ADMIN_EMAIL`, only if set | Account made admin on its first sign-in |
| `Guest__SigningKey` | `infra/deploy.sh`, from `GUEST_SIGNING_KEY`, as the Container Apps secret `guest-signing-key`, only if set | Base64, 32 or more bytes (`openssl rand -base64 48`). Signs guest tokens. Without it guest mode is off and `POST /api/auth/guest` answers 503 |
| `Clerk__SecretKey` | `infra/deploy.sh`, from `CLERK_SECRET_KEY`, as the Container Apps secret `clerk-secret-key`, only if set | Clerk secret key. Deletes the Clerk user when someone deletes their account (ADR-0019). Without it `DELETE /api/auth/me` answers 503 for a Clerk account; a guest can still delete theirs |
| `Guest__LifetimeDays` | not set; default `7` | Days until a guest account and its data are deleted |
| `Guest__PermitsPerHour` | not set; default `5` | Guest accounts one client address can create per hour |
| `ASPNETCORE_HTTPS_PORT` | `infra/deploy.sh` | `443`, the port HTTP requests are redirected to |
| `Database__MigrateOnStartup` | `Dockerfile` | `true`. Applies pending migrations before the app starts |
| `ASPNETCORE_HTTP_PORTS` | `Dockerfile` | `8080` |
| `ASPNETCORE_ENVIRONMENT` | .NET image default | `Production` |

`infra/deploy.sh` itself reads:

| Variable | Required | Value |
|---|---|---|
| `PG_ADMIN_PASSWORD` | always | 16 or more letters, digits and hyphens, not starting with a hyphen. Use the same value on every run; the server is set to it, and every app on it uses it |
| `IMAGE` | first run | Image to run. Later runs keep the running one unless this is set |
| `CLERK_AUTHORITY` | always | Clerk Frontend API URL, e.g. `https://example-1.clerk.accounts.dev` |
| `ADMIN_EMAIL` | no | Becomes `Bootstrap__AdminEmail` |
| `GUEST_SIGNING_KEY` | no, but pass it on every run once set | Becomes `Guest__SigningKey`. A run without it removes the secret |
| `CLERK_SECRET_KEY` | no, but pass it on every run once set | Becomes `Clerk__SecretKey`. A run without it removes the secret |
| `CUSTOM_DOMAIN` | no, but pass it on every run once set | Lower case host name, e.g. `enjazi.mofadel.me`. Becomes `Clerk__AuthorizedParties__1`. A run without it makes sign-in on that name fail |

The image build reads `VITE_CLERK_PUBLISHABLE_KEY`, the Clerk publishable
key, which Vite writes into the bundle. The workflow passes it from the
repository variable of the same name. It is public, so it is a variable and
not a secret.

The workflow reads four repository secrets: `AZURE_CLIENT_ID`,
`AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID`, which identify the Azure
identity it signs in as through OpenID Connect, so no Azure password is stored
anywhere; and `CLERK_SECRET_KEY`, the development instance's secret key, which
the browser tests use to create their Clerk users.

## One-time setup

Needs the Azure CLI and the GitHub CLI, both signed in.

1. Pick the subscription and create the resource group:

   ```sh
   az login
   az account set --subscription "<subscription name or id>"
   az group create --name enjazi-core-rg --location centralindia
   ```

2. Create the identity the workflow signs in as, trust GitHub's tokens for
   pushes to `main`, and give it Contributor on the resource group only. The
   subject carries the account and repository IDs (`@101219769`,
   `@1383630194`) because that is the form GitHub puts in the token; the
   failed `azure/login` step prints it as "subject claim" if it changes.

   ```sh
   SUBSCRIPTION_ID=$(az account show --query id -o tsv)
   TENANT_ID=$(az account show --query tenantId -o tsv)
   APP_ID=$(az ad app create --display-name enjazi-core-github --query appId -o tsv)
   az ad sp create --id "$APP_ID"
   az ad app federated-credential create --id "$APP_ID" --parameters '{
     "name": "github-main",
     "issuer": "https://token.actions.githubusercontent.com",
     "subject": "repo:MoFadel26@101219769/enjazi-core@1383630194:ref:refs/heads/main",
     "audiences": ["api://AzureADTokenExchange"]
   }'
   az role assignment create --assignee "$APP_ID" --role Contributor \
     --scope "/subscriptions/$SUBSCRIPTION_ID/resourceGroups/enjazi-core-rg"
   gh secret set AZURE_CLIENT_ID --body "$APP_ID"
   gh secret set AZURE_TENANT_ID --body "$TENANT_ID"
   gh secret set AZURE_SUBSCRIPTION_ID --body "$SUBSCRIPTION_ID"
   gh variable set VITE_CLERK_PUBLISHABLE_KEY --body "pk_test_..."
   gh secret set CLERK_SECRET_KEY --body "sk_test_..."
   ```

3. Push `main` and wait for the workflow:

   ```sh
   git push origin main
   gh run watch
   ```

   The image job pushes the first image. The deploy job fails this one
   time, because the container app does not exist until step 5.

4. Make the image public so Container Apps can pull it without a
   credential. Open
   `https://github.com/users/MoFadel26/packages/container/enjazi-core/settings`,
   then "Change visibility" and choose Public. GitHub has no CLI or API for
   this.

5. Create the database, the Container Apps environment and the app:

   ```sh
   export PG_ADMIN_PASSWORD=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32)
   echo "$PG_ADMIN_PASSWORD"    # store it; every later run needs the same value
   export IMAGE=ghcr.io/mofadel26/enjazi-core:$(git rev-parse origin/main)
   export CLERK_AUTHORITY=https://example-1.clerk.accounts.dev
   export ADMIN_EMAIL=you@example.com    # optional
   infra/deploy.sh
   ```

   The last line it prints is the app's URL. The first start applies the
   migrations, so the first request can take a minute.

6. Re-run the deploy job from step 3 so the run goes green. It sets the
   image that is already running.

   ```sh
   gh run rerun --failed
   ```

7. If `ADMIN_EMAIL` was set: sign up in the app with that address. It is an
   admin from its first request.

From then on every push to `main` that passes the checks is deployed.

## Custom domain

The app has to be in a standard Container Apps environment. Express
environments have no custom domains: `az containerapp hostname add` fails with
`ExpressCustomDomainsNotSupported`. Azure can migrate an existing environment to
Express after sending a notice, so `infra/deploy.sh` stops if it finds one.
Microsoft says it does not select environments that use a feature Express
lacks, and a custom domain is one (ADR-0022).

The example is `enjazi.mofadel.me`. The order matters: Azure checks the DNS
records before it accepts the name and issues the certificate.

1. Run `infra/deploy.sh` with `CUSTOM_DOMAIN` set, along with the variables
   from step 5 above and `GUEST_SIGNING_KEY` and `CLERK_SECRET_KEY` if the app
   uses them. `PG_ADMIN_PASSWORD` must be the stored value the old app already
   uses. Do not run the line in step 5 that generates one: the script sets the
   server's password, and the old app would lose the database. When the app
   does not exist yet, `IMAGE` is required, and this has to happen before a
   workflow that names the app reaches `main`, or its deploy job fails.

   ```sh
   export CUSTOM_DOMAIN=enjazi.mofadel.me
   infra/deploy.sh
   ```

2. Read the app's host name and the domain verification ID:

   ```sh
   az containerapp show -g enjazi-core-rg -n enjazi-app \
     --query properties.configuration.ingress.fqdn -o tsv
   az containerapp show -g enjazi-core-rg -n enjazi-app \
     --query properties.customDomainVerificationId -o tsv
   ```

3. At the DNS provider, add these two records, or change them if they exist.
   Host names are relative to the zone (`mofadel.me`), so `<sub>` is `enjazi`:

   | Type | Host | Value |
   |---|---|---|
   | CNAME | `<sub>` | the app's host name |
   | TXT | `asuid.<sub>` | the verification ID |

   The verification ID is the same for every app in the subscription, so a TXT
   record made for an earlier app in it already has the right value; compare
   it, do not add a second one.

   The CNAME has to point straight at the app. A proxy or another CNAME in
   between stops the certificate from being issued and renewed. If the zone
   has CAA records, one has to allow `digicert.com`. Wait until the first
   prints the host name from step 2 and the second prints the verification ID:

   ```sh
   dig +short CNAME enjazi.mofadel.me
   dig +short TXT asuid.enjazi.mofadel.me
   ```

4. Add the name to the app, then bind it with a free managed certificate. The
   second command can take several minutes.

   ```sh
   az containerapp hostname add --hostname enjazi.mofadel.me \
     -g enjazi-core-rg -n enjazi-app
   az containerapp hostname bind --hostname enjazi.mofadel.me \
     -g enjazi-core-rg -n enjazi-app \
     --environment enjazi-core-cae --validation-method CNAME
   ```

5. Clerk. A development instance, which this app uses (ADR-0015), needs no
   change in the dashboard.

6. Check it, then sign in on the new address:

   ```sh
   curl -i https://enjazi.mofadel.me/healthz
   ```

   After the next run of `infra/deploy.sh`, confirm the name is still bound:

   ```sh
   az containerapp hostname list -g enjazi-core-rg -n enjazi-app
   ```

7. Only when the new address works, delete the old Express app and its
   environment. The database stays; both apps use the same one. Until then, do
   not merge a database migration: the workflow updates only `enjazi-app`, and
   the old app would run old code on the new schema. First check that
   `dig +short CNAME enjazi.mofadel.me` prints the `enjazi-app` host name, so
   no record is left pointing at a deleted app.

   ```sh
   az containerapp delete -g enjazi-core-rg -n enjazi-core
   az containerapp env delete -g enjazi-core-rg -n enjazi-core-env
   ```

## Running the image locally

```sh
docker network create enjazi
docker run -d --name enjazi-pg --network enjazi \
  -e POSTGRES_PASSWORD=local -e POSTGRES_DB=enjazi_core postgres:16
docker build -t enjazi-core --build-arg VITE_CLERK_PUBLISHABLE_KEY=pk_test_... .
docker run --rm --name enjazi-app --network enjazi -p 127.0.0.1:8080:8080 \
  -e ConnectionStrings__Default="Host=enjazi-pg;Database=enjazi_core;Username=postgres;Password=local" \
  -e Clerk__Authority=https://example-1.clerk.accounts.dev \
  -e Clerk__AuthorizedParties__0=http://127.0.0.1:8080 \
  enjazi-core
```

Then open `http://127.0.0.1:8080`.
