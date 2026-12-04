# Home Assistant with OIDC login: a local demo

A small docker compose setup to try my OpenID Connect login sketch for Home Assistant, without
touching a real installation. It runs:

| URL | What |
|---|---|
| https://ha.localhost | Home Assistant, running the [OIDC branch](https://github.com/rmalchow/core/tree/oidc-login) and the [frontend branch](https://github.com/rmalchow/frontend/tree/oidc-external-step) |
| https://auth.localhost | [PicoIDP](https://gitlab.rand0m.me/share/idp), a small identity provider. It's just handy for testing; any OIDC provider works |
| https://mail.localhost | mailpit, which catches the IdP's mails |

Everything runs on your machine. `*.localhost` always means "this machine", so there's no DNS to
set up.

## Try it

You need docker (with compose), git, curl, jq and openssl. [mkcert](https://github.com/FiloSottile/mkcert)
is optional, but with it your browser trusts the demo certificates without warnings.

```sh
./setup.sh
```

This takes about 10 minutes; building the HA frontend is most of it. At the end it prints the URLs
and the one password every demo account uses.

Then:

1. Open https://ha.localhost, sign in as `owner` and click through the setup wizard. The owner is
   a normal local account, so it still works if the IdP is down.
2. Log out, choose **PicoIDP** on the login page and sign in as one of these:

| User | IdP group | In Home Assistant |
|---|---|---|
| alice | ha-admins | admin |
| bob | ha-users | normal user |
| carol | ha-guests | refused: that group isn't mapped |

Or do the same from the command line: `./try-login.sh alice`.

Without mkcert, either import `certs/ca.pem` into your browser or accept the certificate warnings
(once for ha.localhost, once for auth.localhost).

## What setup.sh does

It's meant to be read; each step is commented.

1. Generates the secrets (`.env`).
2. Makes a certificate for the three hostnames.
3. Clones the two branches and builds the frontend in a `node` container.
4. Starts the IdP and creates a client `ha`, three groups and three users in it.
5. Writes HA's config: the `auth: oidc:` block, the client secret, and the proxy settings.
6. Starts HA and creates the owner account.

The HA part of the config is the interesting bit:

```yaml
auth:
  oidc:
    picoidp:
      name: PicoIDP
      client_id: ha
      client_secret: !secret oidc_client_secret
      metadata_url: https://auth.localhost/.well-known/openid-configuration
      scope: openid profile email groups
      autoprovision: true
      group_mapping:
        ha-admins: system-admin
        ha-users: system-users
      max_session_age: "24:00:00"
```

## Start over

```sh
./reset.sh
```

## Notes

- The HA image is pinned to a nightly from the day the branch was made, so the mounted code and
  the image's dependencies match.
- This is a demo: the passwords are in `.env`, and the IdP's admin is `admin` with the same
  password.
