#!/usr/bin/env bash
# Verwaltet die Benutzer direkt in der Datenbank, per docker exec.
# Läuft dort, wo die Container laufen: auf dem Droplet oder lokal.
set -euo pipefail

PROJECT="${COMPOSE_PROJECT_NAME:-user_mgmt_service}"

usage() {
  cat <<EOF
Verwendung: $(basename "$0") <befehl> [argumente]

  list                                  Alle Benutzer mit Rollen anzeigen
  create <email> <vorname> <nachname>   Benutzer anlegen (fragt nach dem Passwort)
  password <email>                      Neues Passwort setzen
  admin <email>                         Admin-Rolle geben (Benutzer ändern und löschen)
  unadmin <email>                       Admin-Rolle entziehen
  delete <email>                        Benutzer löschen (fragt nach)
  psql                                  SQL-Konsole der Datenbank öffnen
EOF
}

die() {
  echo "Fehler: $*" >&2
  exit 1
}

# Container über die Compose-Labels finden, damit keine .env nötig ist
container() {
  local id
  id=$(docker ps -q \
    --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.service=$1" | head -n 1)
  [ -n "$id" ] || die "Container '$1' im Projekt '$PROJECT' läuft nicht."
  echo "$id"
}

# Liest SQL von stdin. Werte kommen als psql-Variablen (:'name') und werden so sicher escaped.
# NEW_PASSWORD geht als Umgebungsvariable mit, damit es nicht in der Prozessliste steht.
sql() {
  local db
  db=$(container postgres)
  docker exec -i -e NEW_PASSWORD "$db" sh -c \
    'exec psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"' sh "$@"
}

require_user() {
  local count
  count=$(sql -At -v email="$1" <<<"SELECT count(*) FROM users WHERE lower(email) = lower(:'email');")
  [ "$count" != 0 ] || die "Benutzer '$1' gibt es nicht."
}

read_password() {
  local repeat
  read -rsp "Passwort: " NEW_PASSWORD
  echo >&2
  read -rsp "Passwort wiederholen: " repeat
  echo >&2
  [ "$NEW_PASSWORD" = "$repeat" ] || die "Die Passwörter stimmen nicht überein."
  [ "${#NEW_PASSWORD}" -ge 8 ] || die "Das Passwort braucht mindestens 8 Zeichen."
  export NEW_PASSWORD
}

# Registriert über das Backend, weil nur dieses die Passwörter mit Argon2 hashen kann
register() {
  local app json
  app=$(container app)
  json=$(sql -At -v email="$1" -v first="$2" -v last="$3" <<'EOF'
\getenv pw NEW_PASSWORD
SELECT json_build_object('email', lower(:'email'), 'firstName', :'first', 'lastName', :'last', 'password', :'pw');
EOF
  )
  docker exec -i "$app" sh -c \
    'wget -q -O /dev/null --header "Content-Type: application/json" --post-data "$(cat)" http://127.0.0.1:8080/users/register' \
    <<<"$json" || die "Das Backend hat die Registrierung abgelehnt."
}

cmd_list() {
  sql <<'EOF'
SELECT u.email, u.first_name AS vorname, u.last_name AS nachname,
       coalesce(string_agg(r.name, ', ' ORDER BY r.name), '-') AS rollen,
       to_char(u.created_at, 'YYYY-MM-DD HH24:MI') AS erstellt
FROM users u
LEFT JOIN users_role ur ON ur.users_id = u.id
LEFT JOIN role r ON r.id = ur.role_id
GROUP BY u.id
ORDER BY u.created_at;
EOF
}

cmd_create() {
  local count
  count=$(sql -At -v email="$1" <<<"SELECT count(*) FROM users WHERE lower(email) = lower(:'email');")
  [ "$count" = 0 ] || die "Benutzer '$1' gibt es schon."
  read_password
  register "$1" "$2" "$3"
  echo "Benutzer '$1' angelegt."
}

# Hash über einen temporären Benutzer erzeugen, übernehmen und den temporären wieder löschen
cmd_password() {
  local tmp
  require_user "$1"
  read_password
  tmp="reset-$(date +%s)-$$@example.com"
  register "$tmp" tmp tmp
  sql --single-transaction -v email="$1" -v tmp="$tmp" <<'EOF'
UPDATE users SET password = (SELECT password FROM users WHERE email = :'tmp'), modified_at = now()
WHERE lower(email) = lower(:'email');
DELETE FROM users WHERE email = :'tmp';
EOF
  echo "Passwort für '$1' geändert."
}

cmd_admin() {
  require_user "$1"
  sql --single-transaction -v email="$1" <<'EOF'
INSERT INTO authority (id, name)
VALUES (gen_random_uuid(), 'USER_MODIFY'), (gen_random_uuid(), 'USER_DELETE')
ON CONFLICT (name) DO NOTHING;

INSERT INTO role (id, name) VALUES (gen_random_uuid(), 'ADMIN')
ON CONFLICT (name) DO NOTHING;

INSERT INTO role_authority (role_id, authority_id)
SELECT r.id, a.id FROM role r, authority a
WHERE r.name = 'ADMIN' AND a.name IN ('USER_MODIFY', 'USER_DELETE')
ON CONFLICT DO NOTHING;

INSERT INTO users_role (users_id, role_id)
SELECT u.id, r.id FROM users u, role r
WHERE lower(u.email) = lower(:'email') AND r.name = 'ADMIN'
ON CONFLICT DO NOTHING;
EOF
  echo "'$1' ist jetzt Admin."
}

cmd_unadmin() {
  require_user "$1"
  sql -v email="$1" <<'EOF'
DELETE FROM users_role
WHERE users_id IN (SELECT id FROM users WHERE lower(email) = lower(:'email'))
  AND role_id = (SELECT id FROM role WHERE name = 'ADMIN');
EOF
  echo "'$1' ist kein Admin mehr."
}

cmd_delete() {
  local answer
  require_user "$1"
  read -rp "Benutzer '$1' endgültig löschen? [j/N] " answer
  case "$answer" in
    j | J | y | Y) ;;
    *) die "Abgebrochen." ;;
  esac
  # Zuerst Verweise auf den Benutzer entfernen, sonst verhindern Foreign Keys das Löschen
  sql --single-transaction -v email="$1" <<'EOF'
SELECT id AS uid FROM users WHERE lower(email) = lower(:'email') \gset
UPDATE users SET created_by = NULL WHERE created_by = :'uid';
UPDATE users SET last_modified_by = NULL WHERE last_modified_by = :'uid';
DELETE FROM users_role WHERE users_id = :'uid';
DELETE FROM users WHERE id = :'uid';
EOF
  echo "Benutzer '$1' gelöscht."
}

cmd_psql() {
  local db
  db=$(container postgres)
  docker exec -it "$db" sh -c 'exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
}

# Prüft die Anzahl Argumente: need <erwartet> <vorhanden>
need() {
  if [ "$1" -ne "$2" ]; then
    usage >&2
    exit 2
  fi
}

command="${1:-}"
[ $# -eq 0 ] || shift

case "$command" in
  list | psql) need 0 $#; "cmd_$command" ;;
  create) need 3 $#; cmd_create "$@" ;;
  password | admin | unadmin | delete) need 1 $#; "cmd_$command" "$@" ;;
  help | -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
