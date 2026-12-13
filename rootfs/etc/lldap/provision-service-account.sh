#!/bin/sh
# Creates the "service" account in LLDAP, adds it to lldap_admin, and sets its password.
# Uses the initial admin login (LLDAP_LDAP_USER_PASS). The password is kept on the global_env volume.
set -eu

base="${LLDAP_HTTP_URL:-http://127.0.0.1:17180}"
svc_user="${LLDAP_SERVICE_USER:-service}"
pass_file="${LLDAP_SERVICE_PASSWORD_FILE:-/var/environment/global-env/lldap_service_password}"
set_password_bin="${LLDAP_SET_PASSWORD_BIN:-/opt/lldap/lldap_set_password}"

if [ ! -s "$pass_file" ]; then
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24 > "$pass_file"
  else
    python3 -c 'import secrets; print(secrets.token_urlsafe(24))' > "$pass_file"
  fi
fi

i=0
until curl -fsS -o /dev/null "$base/" 2>/dev/null; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then
    echo "lldap-service-account: LLDAP did not become ready" >&2
    exit 1
  fi
  sleep 1
done

login=$(jq -n --arg u admin --arg p "$LLDAP_LDAP_USER_PASS" '{username: $u, password: $p}')
token=$(curl -fsS -H 'Content-Type: application/json' -d "$login" "$base/auth/simple/login" | jq -r .token)

gql() {
  curl -fsS -H "Authorization: Bearer $token" -H 'Content-Type: application/json' -d "$1" "$base/api/graphql"
}

# Check first so an existing account or membership does not make LLDAP log a
# UNIQUE constraint error on every boot.
user_query=$(jq -n --arg u "$svc_user" '{query: "query($u: String!) { user(userId: $u) { id } }", variables: {u: $u}}')
user_id=$(gql "$user_query" 2>/dev/null | jq -r '.data.user.id // empty' 2>/dev/null || true)
if [ -z "$user_id" ]; then
  create=$(jq -n --arg id "$svc_user" '{query: "mutation($u: CreateUserInput!) { createUser(user: $u) { id } }", variables: {u: {id: $id, email: "service@localhost", displayName: "Service account"}}}')
  gql "$create" >/dev/null 2>&1 || echo "lldap-service-account: user $svc_user not created (may already exist)" >&2
fi

group_id=$(gql '{"query": "{ groups { id displayName } }"}' | jq -r '.data.groups[] | select(.displayName == "lldap_admin") | .id')
member_query=$(jq -n --arg u "$svc_user" '{query: "query($u: String!) { user(userId: $u) { groups { id } } }", variables: {u: $u}}')
is_member=$(gql "$member_query" 2>/dev/null | jq -r --argjson g "$group_id" '.data.user.groups[]? | select(.id == $g) | .id' 2>/dev/null || true)
if [ -z "$is_member" ]; then
  member=$(jq -n --arg u "$svc_user" --argjson g "$group_id" '{query: "mutation($u: String!, $g: Int!) { addUserToGroup(userId: $u, groupId: $g) { ok } }", variables: {u: $u, g: $g}}')
  gql "$member" >/dev/null 2>&1 || echo "lldap-service-account: $svc_user not added to lldap_admin (may already be a member)" >&2
fi

LLDAP_USER_PASSWORD=$(cat "$pass_file") "$set_password_bin" \
  --base-url "$base" --admin-username admin --admin-password "$LLDAP_LDAP_USER_PASS" --username "$svc_user"
echo "lldap-service-account: $svc_user is ready"
