# Deployment: GitHub Secrets einrichten

Bei jedem Push auf `main` baut GitHub Actions die Docker-Images für Backend und Frontend, verbindet sich per SSH mit unserem DigitalOcean Droplet und startet dort Traefik (HTTPS), Frontend, Backend und Datenbank mit Docker Compose. Die Zugangsdaten dafür liegen in GitHub Secrets, weil das Repo öffentlich ist und sie nicht im Code stehen dürfen.

Eintragen unter: **Repo → Settings → Secrets and variables → Actions → New repository secret**

Die Namen müssen genau so geschrieben sein wie hier.

## Übersicht

| Secret | Wert | Wieso |
|---|---|---|
| `DO_HOST` | DNS-Name oder IP des Droplets, ohne `http://` und ohne Port | Damit GitHub weiss, auf welchen Server deployt wird |
| `DO_USER` | `root` | Benutzer für die SSH-Anmeldung |
| `DO_SSH_KEY` | Privater Deploy-Key, komplett | Damit sich GitHub ohne Passwort auf dem Droplet anmelden kann |
| `DO_KNOWN_HOSTS` | Host-Key des Droplets | Damit GitHub prüfen kann, dass es wirklich unser Server ist |
| `SPRING_DATASOURCE_USERNAME` | z. B. `usermgmt` | Datenbank-Benutzer, für Postgres und die App |
| `SPRING_DATASOURCE_PASSWORD` | Zufälliges Passwort | Datenbank-Passwort, für Postgres und die App |
| `JWT_ISSUER` | z. B. `user-mgmt-service` | Steht als Aussteller in jedem Login-Token |
| `JWT_SECRET` | Zufälliger Base64-Wert | Damit signiert die App die Login-Tokens. Wer ihn kennt, kann sich als beliebiger Benutzer ausgeben |
| `CF_DNS_API_TOKEN` | Cloudflare API-Token mit der Berechtigung *Zone → DNS → Edit* für unsere Domain | Damit beweist Traefik gegenüber Let's Encrypt, dass uns die Domain gehört, und bekommt das HTTPS-Zertifikat |
| `TRAEFIK_DASHBOARD_AUTH` | Benutzer und bcrypt-Hash im htpasswd-Format | Login für das Traefik-Dashboard |
| `ACME_EMAIL` | E-Mail-Adresse für Let's Encrypt | Kontaktadresse des Let's-Encrypt-Kontos. Als Secret, weil das Repo öffentlich ist |

`GITHUB_TOKEN` müssen wir nicht anlegen, das stellt GitHub automatisch bereit. Das Droplet lädt damit das Docker-Image herunter.

## Variable `DOMAIN`

Die Domain ist nicht geheim und steht deshalb als **Variable** statt als Secret im Repo: **Settings → Secrets and variables → Actions → Variables → New repository variable**, Name `DOMAIN`, Wert z. B. `usermgmt.da2o.xyz`.

Daraus entstehen die Adresse des Frontends, die Backend-URL im Frontend-Build und die Adresse des Traefik-Dashboards (`traefik.<DOMAIN>`).

## Dashboard-Login erstellen (`TRAEFIK_DASHBOARD_AUTH`)

Auf dem Mac (`htpasswd` ist vorinstalliert), `<passwort>` ersetzen:

```bash
htpasswd -nbB admin '<passwort>' | gh secret set TRAEFIK_DASHBOARD_AUTH -R patrickkellerabbts/user_mgmt_service
```

Über die Website: Die Ausgabe von `htpasswd -nbB admin '<passwort>'` komplett als Secret eintragen, sie sieht so aus: `admin:$2y$05$...`

Zusätzlich braucht das Dashboard einen DNS-Eintrag in Cloudflare: A-Record `traefik.<DOMAIN>` auf die IP des Droplets, Proxy-Status **DNS only** (graue Wolke).

## SSH-Key erstellen (`DO_SSH_KEY`)

Auf dem Droplet als `root`:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/do_deploy -N "" -C github-actions
cat ~/.ssh/do_deploy.pub >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
cat ~/.ssh/do_deploy
```

Die letzte Ausgabe vollständig ins Secret kopieren, mit den Zeilen `-----BEGIN OPENSSH PRIVATE KEY-----` und `-----END OPENSSH PRIVATE KEY-----`.

Danach den privaten Key auf dem Droplet löschen. Der Server braucht nur den öffentlichen Teil in `authorized_keys`:

```bash
rm ~/.ssh/do_deploy
```

## Host-Key auslesen (`DO_KNOWN_HOSTS`)

Auf dem Droplet, `<HOST>` durch genau den Wert aus `DO_HOST` ersetzen (DNS-Name oder IP):

```bash
echo "<HOST> $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"
```

Die ganze Zeile ins Secret kopieren. Sie sieht so aus: `<HOST> ssh-ed25519 AAAA...`. Stimmt `<HOST>` nicht mit `DO_HOST` überein, bricht das Deployment mit `Host key verification failed` ab.

## Passwort und JWT-Secret erzeugen

```bash
openssl rand -hex 24      # SPRING_DATASOURCE_PASSWORD
openssl rand -base64 48   # JWT_SECRET
```

`JWT_SECRET` muss gültiges Base64 sein, sonst funktioniert der Login nicht. Also keinen eigenen Text verwenden.

## Gut zu wissen

- **Secrets nie committen oder per Chat verschicken.** GitHub zeigt sie nach dem Speichern nicht mehr an, man kann sie nur überschreiben.
- **Datenbank-Benutzer und -Passwort nach dem ersten Deployment nicht nur im Secret ändern.** Postgres übernimmt sie nur beim allerersten Start, danach könnte sich die App nicht mehr verbinden.
- **Neues `JWT_SECRET`:** Alle bestehenden Logins werden ungültig, Benutzer müssen sich neu anmelden.
- **Neues Droplet oder neue Adresse:** `DO_HOST` und `DO_KNOWN_HOSTS` anpassen. Bei einem neuen Droplet auch den SSH-Key neu einrichten.
- **Geänderte Secrets** gelten erst ab dem nächsten Deployment. Manuell starten: **Actions → CI/CD → Run workflow** auf `main`.

## Frontend

Das Frontend liegt im Repo `auth_portal`. Die Pipeline in diesem Repo holt davon immer den Stand von `main` und deployt ihn zusammen mit dem Backend. Zusätzliche Secrets braucht es dafür nicht.

- **Nur das Frontend geändert?** Ein Push in `auth_portal` löst kein Deployment aus. Danach hier **Actions → CI/CD → Run workflow** auf `main` starten.
- **Lokal starten:** Beide Repos nebeneinander klonen, hier `.env` anlegen und `docker compose up --build` ausführen. Das Frontend läuft dann auf `http://localhost:3000`.

| Adresse | Ziel |
|---|---|
| `https://<HOST>/api/users/...` | Backend |
| `https://<HOST>/...` (alles andere) | Frontend |
| `https://traefik.<HOST>/dashboard/` | Traefik-Dashboard, mit Login |

## Benutzer verwalten

Das Script `scripts/users.sh` verwaltet die Benutzer per `docker exec` direkt in der Datenbank. Das Deployment kopiert es aufs Droplet:

```bash
ssh root@<HOST>
cd ~/user_mgmt_service
./users.sh list
```

| Befehl | Wirkung |
|---|---|
| `./users.sh list` | Alle Benutzer mit Rollen anzeigen |
| `./users.sh create <email> <vorname> <nachname>` | Benutzer anlegen, fragt nach dem Passwort |
| `./users.sh password <email>` | Neues Passwort setzen |
| `./users.sh admin <email>` | Admin-Rolle geben (`USER_MODIFY`, `USER_DELETE`) |
| `./users.sh unadmin <email>` | Admin-Rolle entziehen |
| `./users.sh delete <email>` | Benutzer löschen, fragt vorher nach |
| `./users.sh psql` | SQL-Konsole öffnen |

Passwörter nie direkt per SQL setzen: Die App erwartet einen Argon2-Hash. Das Script lässt ihn deshalb vom Backend erzeugen.

## Prüfen

Unter **Actions** müssen alle drei Jobs grün sein. Danach zeigt `https://<HOST>` die Login-Seite, und `https://<HOST>/api/users/me` antwortet ohne Login mit `403`. Das ist richtig so und zeigt, dass das Backend erreichbar ist.
