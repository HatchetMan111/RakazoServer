# 🤖 Rakazo – Proxmox-Installer

Ein-Klick-Installer für [Rakazo](https://github.com/elie222/rakazo) (Apache-2.0) auf Proxmox VE –
im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE/).

**Rakazo** ist eine Self-Hosted-Alternative zu **Grok-Bots**: persistente KI-Teamkollegen mit
Gedächtnis, Routinen und eigenen „Computern" (Sandbox-Desktops), erreichbar über Web & Mobile.
Die Web-UI ist eine moderne **React-19/Vite**-Single-Page-App; im Hintergrund arbeiten
PostgreSQL, eine API, ein Worker (Graphile) und ein Sandbox-Supervisor, der bei Bedarf
Docker-Computer als Geschwister-Container startet.

## Installation (Einzeiler, auf dem Proxmox-Host als root)

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/RakazoServer/main/install/rakazo.sh)"
```

> ⚠️ **`--no-cache --no-cookies`** ist Absicht — ein schlichter `wget -qLO -` kann einen
> STALE-Cache-Treffer landen (alter Installer, neue Fixes fehlen). Die `INSTALLER_VERSION`
> am Anfang der Ausgabe zeigt immer, welchen Stand man erwischt hat.

Das Script:

- erstellt einen **unprivilegierten LXC** (Default: **4 vCPU, 8 GB RAM, 20 GB Disk**,
  Debian 13 bevorzugt, `nesting=1 keyctl=1`, `onboot=1`, Hostname `rakazo`, nächste freie
  CT-ID ab 200)
- installiert Docker CE und lädt die **offizielle Compose-Datei + `.env`-Beispiel direkt vom
  Upstream** (`elie222/rakazo`, GitHub-first – kein Drift, kein Build im CT)
- erzeugt `.env` mit **6 Pflicht-Secrets** (`openssl rand`) nach dem exakten Schema der
  offiziellen `install-images.sh`: `POSTGRES_PASSWORD`, `POSTGRES_APP_PASSWORD`,
  `BETTER_AUTH_SECRET`, `ENCRYPTION_KEY`, `SCREEN_PROXY_SECRET`, `SANDBOX_SUPERVISOR_TOKEN`
- setzt `RAKAZO_WEB_BIND=0.0.0.0` (LAN statt Loopback) und `SANDBOX_COMPUTER_EGRESS=open`
  (im unprivilegierten LXC sind keine Host-iptables-Regeln möglich)
- hält die **Origin-Variablen** (`BETTER_AUTH_URL`/`WEB_ORIGIN`/`API_URL`/`RAKAZO_HOST`)
  per Boot-Sync auf der echten CT-IP → **LAN-Login ohne „Invalid origin"**
- **DHCP-IP-Wechsel-Falle:** die alte Origin landet in `RAKAZO_EXTRA_AUTH_ORIGINS`, damit
  nach einem IP-Wechsel nicht jede weitere Adresse mit `403 INVALID_ORIGIN` abgewiesen wird
- Postgres bleibt komplett im **internen Compose-Netz** (kein 5432-Exposure), nur die Web-UI
  ist über `0.0.0.0:<PORT>` erreichbar
- richtet **systemd** ein (`rakazo.service`, `Restart=on-failure`, detached `compose up -d --wait`)
  → reboot-sicher. (`Restart=always` wäre bei `Type=oneshot` eine Endlosschleife: der
  Restart feuert auch nach EINEM sauberen Durchlauf.)
- verifiziert: Service aktiv, Compose-Kern-Services oben, Web-UI antwortet, vom Host erreichbar

Am Ende bekommst du die URL: `http://<LXC-IP>:5173` (5173 = Upstream-Default).

### Optionen (hinter dem schließenden Anführungszeichen anhängen)

```bash
... " --id 210 --memory 8192 --port 5173
... " --ip 192.168.1.50/24 --gateway 192.168.1.1     # statische IP (empfohlen)
... " --openrouter-key sk-or-v1-DEIN-ECHTER-KEY     # Modell-Key direkt setzen
... " --version v0.9.0                                # Image-Pin (statt latest)
... " --sshkey ~/.ssh/id_ed25519.pub                  # Key-Login als root im CT
... " --force                                         # bestehenden CT neu aufsetzen
```

> **Image-Pin:** `--version` setzt `RAKAZO_IMAGE_TAG` in der `.env` **und** in
> `/etc/rakazo.env` (EnvironmentFile der Unit). Verifiziert mit echtem Compose: der Pin
> landet in `ghcr.io/elie222/rakazo/app:<tag>`. `latest` folgt jedem stabilen Release,
> `edge` wäre ein Prerelease-Stand (nicht empfohlen). Die Tags sind `vX.Y.Z` (mit `v`).

## ⚠️ Modell-Key (damit die Bots „denken" können)

Rakazo braucht einen **Modell-Provider-Key** (BYOA), um Antworten zu erzeugen — der Stack
**bootet aber garantiert OHNE Key** (die UI ist erreichbar, das Onboarding läuft). Einen Key
jederzeit nachrüsten:

```bash
... " --update --openrouter-key sk-or-v1-DEIN-ECHTER-KEY
```

> `sk-or-v1-...` ist ein Platzhalter und wird vom Installer **abgelehnt** (genau wie ein
> zu kurzer Key) — sonst landet ein unbrauchbarer Wert in der `.env`.

Andere Provider (z. B. `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, …) einfach in
`/opt/rakazo/.env` eintragen und `--update` laufen lassen. Details:
[docs/self-host-configuration.md](https://github.com/elie222/rakazo/blob/main/docs/self-host-configuration.md).

## Update / Deinstall / Status

```bash
... " --update        # Images neu ziehen, .env/Daten bleiben erhalten
... " --uninstall     # Container stoppen + löschen (ALLE Daten weg!)
... " --status        # Status von Service, Stack, Web-UI, Modell-Key
... " --debug         # voller bash -x-Trace (bei Fehlern)
```

## Architektur im Container

| Dienst      | Rolle                                                        |
|-------------|--------------------------------------------------------------|
| `postgres`  | Datenbank (internes Netz, kein Host-Port)                    |
| `migrate`   | Schema-Migration (One-Shot, als DB-Owner)                    |
| `supervisor`| startet Sandbox-Computer via Docker-Socket (root-nah)        |
| `api`       | Hono/oRPC-API + Better Auth (Loopback, web proxied dorthin)  |
| `worker`    | Graphile-Worker (Jobs, E-Mail, geplante Läufe)              |
| `web`       | React/Vite-SPA (`vite preview`), `0.0.0.0:5173`             |
| `computer`  | Image-Stub; echte Computer spawnt der Supervisor bei Bedarf  |

`tailscale`/`tailscale-ingress`/`updater` sind **opt-in** (Compose-`profiles`) und starten
nicht automatisch.

## Ressourcenbedarf

Rakazo ist **schwerer** als ein typischer LXC: Postgres + API + Worker + Supervisor + Web +
Docker-Daemon + gespawnte Computer. Default **8 GB RAM / 4 vCPU**. Wenn `docker compose pull`
vom OOM-Killer gekillt wird (Exit 137), RAM erhöhen:

```bash
... " --memory 12288 --swap 4096
```

## Verifikation (Selbsttest des Scripts)

Das Script prüft nach der Installation selbst:

- `systemctl is-active rakazo`
- Compose-Kern-Services (`postgres`, `api`, `web`) im Zustand `running`
- Web-UI antwortet auf `http://127.0.0.1:5173/` (HTTP 2xx/3xx)
- Web-UI ist von der CT-IP aus erreichbar (Host-Check)

`--status` zeigt zusätzlich den Stack-Zustand; ein `restarting` wird **separat** gewarnt
(Container in Startschleife) und nicht als „läuft" ausgegeben.

Bei Fehlern wird die **komplette Fehlerkette** ausgegeben (Exit-Code, Zeile, Befehl,
Log-Auszüge, `docker compose ps/logs`, `journalctl`) + Hinweis auf `--debug`.

## Deinstallation

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/RakazoServer/main/install/rakazo.sh)" -- --uninstall
```

Entfernt den Container mit **allen Daten** (Postgres-Volume, Computer-Homes). Für Backups
vorher `pct backup` / `vzdump` nutzen und **`ENCRYPTION_KEY` aus `/opt/rakazo/.env` sichern** —
verschlüsselte Inhalte sind ohne ihn nicht wiederherstellbar.

## Tests

Der Mock-Harness testet den Installer End-to-End gegen eine gemockte Proxmox-/Docker-Umgebung
(kein echter PVE-Host nötig):

```bash
bash harness/run.sh
```

196 Assertions: Argumente, `$0`-Fallback, nackter `--`-Trenner, Platzhalter-/Kurz-Key-Abwehr,
CT-ID-Vergabe, Arch-Filter, Install (Bootstrap + Upstream-Download + Secrets + Origin-Sync +
systemd), Image-Pin (`/etc/rakazo.env` + `EnvironmentFile`), Extra-Origins bei DHCP-Wechsel,
Update, Uninstall, Status, Fehlerketten.

Die Suite ist zusätzlich gegen das **echte** Upstream-Compose validiert (Compose v5
`config`): Pflicht-Secrets greifen, `RAKAZO_IMAGE_TAG` landet im Image-Tag, Web-UI bindet auf
`0.0.0.0:<PORT>`, API bleibt auf `127.0.0.1`.

## Lizenz

Installer: MIT (siehe [LICENSE](LICENSE)). Rakazo selbst: Apache-2.0.