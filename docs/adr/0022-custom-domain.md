# ADR-0022: A custom domain, on a standard Container Apps environment

**Status:** accepted
**Date:** 2026-12-16

## Context

The app should be served at `enjazi.mofadel.me`, a domain we own.

The environment ADR-0014's script created, `enjazi-core-env`, is now an Express
environment. The script never asked for Express. Microsoft migrates some
existing environments to it automatically, after a notice, unless the owner
opts out, and migration sets `environmentMode` to `Express`. A new environment
created without `--environment-mode` also came out as Express on 2026-12-16,
although Microsoft's FAQ says new ones are standard by default, so the script
asks for `WorkloadProfiles` by name. Express has no custom domains, so
`az containerapp hostname add` fails with `ExpressCustomDomainsNotSupported`.
Source: <https://learn.microsoft.com/en-us/azure/container-apps/express-faq>.

Only environments that use nothing Express lacks are selected for migration.
Once a custom domain is bound, the environment is not one of them.

## Decision

A new standard environment, `enjazi-core-cae`, in the same resource group and
region, and a new container app in it, `enjazi-app`. App names are unique in a
resource group, so the new name lets the old app keep running until the new
address works. The database server and database do not change.

`infra/deploy.sh` stops if the environment's mode is `Express`.

The API accepts two origins in `Clerk:AuthorizedParties`: the app's
`azurecontainerapps.io` address and, when `CUSTOM_DOMAIN` is set,
`https://<that name>`. On either address the page and the API share one origin
(ADR-0008), so there is no CORS and the app's code does not change.

The hostname and its managed certificate are added by hand (docs/deploy.md).
The DNS records have to exist first, and they need values that only exist after
the app has been created.

## Rejected

*A proxy such as Cloudflare or Azure Front Door in front of the Express app.*
One more service to configure and keep, and the app would have to trust it for
the original host name. Express would also still be the thing deciding what the
app can do.

*Keep the `azurecontainerapps.io` address.* No work, but no domain of our own,
which a Clerk production instance also needs (ADR-0015).

*A new resource group.* The database, the workflow's role assignment and its
`RESOURCE_GROUP` are all tied to `enjazi-core-rg`, and a second environment can
live there beside the first.

## Consequences

- The default address changes, because it contains the app and environment
  names.
- Sessions and local browser data belong to an origin, so users sign in again
  on the new address. A guest cannot: the guest token is in the old origin's
  `localStorage`, so the guest account is reachable only there, and is lost
  once the old app is deleted. A guest keeps their data by signing up on the
  old address before then, and signing in on the new one.
- While both apps run, live chat messages do not cross between them, because
  there is no SignalR backplane. They are saved and show on the next fetch.
- `CUSTOM_DOMAIN` has to be passed on every run of `infra/deploy.sh`, like the
  secrets.
- Clerk stays on the development instance. Moving to a production instance is
  now possible and is a separate change.
