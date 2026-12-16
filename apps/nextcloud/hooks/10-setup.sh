#!/bin/sh
# Hook entrypointu obrazu nextcloud: /docker-entrypoint-hooks.d/before-starting/*.sh
# odpala się przy KAŻDYM starcie poda (po instalacji/upgradzie), jako www-data,
# z env kontenera. Musi być idempotentny - to jest "konfiguracja jako kod":
# zmiana tutaj + restart poda = zmiana w Nextcloudzie.
set -eu
occ() { php /var/www/html/occ --no-interaction "$@"; }

echo "== appki: tylko kalendarz i zadania + SSO"
for app in calendar tasks user_oidc; do
    # install pada, gdy appka już jest (także wyłączona) - wtedy wystarczy enable
    occ app:install "$app" >/dev/null 2>&1 || true
    occ app:enable "$app"
done
# zbędne domyślne appki; każda dodatkowa to ryzyko przy upgradzie majora
for app in dashboard firstrunwizard recommendations photos weather_status \
           survey_client nextcloud_announcements support app_api; do
    occ app:disable "$app" >/dev/null 2>&1 || true
done

echo "== system"
occ background:cron
occ config:system:set defaultapp --value="calendar,tasks,files"
occ config:system:set default_phone_region --value="PL"
occ config:system:set maintenance_window_start --type=integer --value=1
occ config:system:set memcache.local --value='\OC\Memcache\APCu'
# auth.ugard.win rozwiązuje się na 192.168.10.253 (traefik); bez tego
# user_oidc dostaje "violates local access rules" przy discovery
occ config:system:set allow_local_remote_servers --type=boolean --value=true

echo "== SSO: Authelia (client 'nextcloud' w apps/authelia/configuration.yml)"
occ config:system:set user_oidc default_token_endpoint_auth_method --value=client_secret_post
occ config:system:set user_oidc enrich_login_id_token_with_userinfo --type=boolean --value=true
# uid = login z LLDAP (preferred_username), nie hash z sub; logować się mogą
# tylko homelab_users i lldap_admin (grupy zakładane w Nextcloudzie przy logowaniu)
occ user_oidc:provider Authelia \
    --clientid="nextcloud" \
    --clientsecret="$OIDC_CLIENT_SECRET" \
    --discoveryuri="https://auth.ugard.win/.well-known/openid-configuration" \
    --scope="openid email profile groups" \
    --unique-uid=0 \
    --mapping-uid=preferred_username \
    --mapping-display-name=name \
    --mapping-email=email \
    --group-provisioning=1 \
    --mapping-groups=groups \
    --group-whitelist-regex='/^(homelab_users|lldap_admin)$/' \
    --group-restrict-login-to-whitelist=1
# strona logowania od razu przekierowuje do Authelii. Lokalny admin
# (awaryjnie): https://nextcloud.ugard.win/login?direct=1
occ config:app:set --type=string --value=0 user_oidc allow_multiple_user_backends

echo "== setup OK"
