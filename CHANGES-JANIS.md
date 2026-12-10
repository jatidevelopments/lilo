# Lilo Janis: Abweichungen vom offiziellen Lilo

Eigene Eingriffe in Lilo-Dateien tragen den Kommentar `janis:`. Spec: `~/Vault/docs/auftraege/2026-12-09-lilo-one-app/SPEC-v1.md`.

## Phase 0 · Fork isoliert (R-F1, R-F2)

| Was | Wo | Warum |
|---|---|---|
| App-ID `fr.arouillard.lilo.janis` (Debug `.janis.debug`), Name „Lilo Janis“ | `project.yml`, `Lilo/App/BuildIdentity.swift` | läuft neben dem offiziellen Lilo; eigene Defaults, WebKit-Daten, Schlüsselbund |
| Datenordner `Lilo-Janis` (Debug `Lilo-Janis-Debug`), darin der Agenten-Socket | `BuildIdentity.dataFolderName` | `lilo-mcp` des Forks erreicht nur den Fork |
| Power-Helper-Daemon `fr.arouillard.lilo.janis(.debug).power` | `LiloPowerHelper/*.plist`, `project.yml` | ersetzt nie den Helper des offiziellen Lilo |
| Sparkle aus (leerer `SPARKLE_PUBLIC_ED_KEY` in Release) | `Xcode/Configs/Release.xcconfig` | Updates nur durch uns |
| Installationsziel `/Applications/Lilo Janis.app` | `scripts/build-app.sh` | überschreibt nie `Lilo.app` |
| `lilo-mcp` spricht nur mit einem Lilo-Janis-Prozess (Peer-Prüfung am Socket) und startet nur ein Lilo-Janis-Bundle | `LiloMCP/main.swift` | ein umgebogener Datenordner oder Socket erreicht nie das offizielle Lilo |
| Signatur-IDs `fr.arouillard.lilo.janis.power-helper` und `.janis.mcp` | `project.yml`, `PowerHelperProtocol.swift` | Helper und Relay gehören zum Fork |
| Native-Messaging-Hosts aus dem eigenen Datenordner | `NativeMessaging.swift` | nie die des offiziellen Lilo |
| `browser_config` liefert `app` (Bundle-ID) | `AgentBrowserConfig.swift` | Agent erkennt den Fork |
| URL-Typ `$(PRODUCT_BUNDLE_IDENTIFIER).web` | `Info.plist` | eigener Registrierungsname |
| Installation ersetzt nur Lilo-Janis-Bundles, nur bei beendeter App; Release sichert vorher App und Daten (`*.previous`), `scripts/janis-rollback.sh` stellt sie zurück | `scripts/build-app.sh`, `scripts/janis-rollback.sh` | R-F2 |

## Bewusst nicht geändert (Codex-Prüfung 10.12.)

- MCP-Servername bleibt `lilo`: für Agenten ersetzt der Fork das offizielle Lilo; „Connect“ im offiziellen Lilo würde den Eintrag zurückbiegen, also dort nicht klicken.
- Kein 15-s-Warten beim Start von `lilo-mcp`: Codex startet MCP-Server mit 10 s Zeitlimit. Es bleibt bei Lilos 2 s; danach antworten Werkzeuge mit „Lilo Janis is not responding / not accepting agents“, und die Brücke verbindet sich neu, sobald Lilo Janis läuft.
- Kein DMG/ZIP-Vertrieb des Forks: Installation nur über `make install`, deshalb bleiben DMG-Einstellungen und Doku-Generator unverändert.
- Sparkle-Feed-URL bleibt in `Info.plist`, ist aber ohne Schlüssel wirkungslos (kein Updater, Einstellungen zeigen „nicht verfügbar“).

## Bauen

`export LILO_DEBUG_TEAM_ID=XGPFUV3LSJ LILO_DEBUG_CODE_SIGN_IDENTITY="Apple Development: Janis Tirtey"`, `LILO_TEAM_ID` leer lassen, dann `make install` (Release, Development-Signatur, ohne Notarisierung).

## Fixes aus dem ersten vollen Prüflauf (10.12.)

| Was | Wo | Warum |
|---|---|---|
| `app` in der Allowlist von `browser_config` | `AgentBrowserConfig.swift`, Test | sonst lässt der Allowlist-Filter das neue Feld fallen |
| Deckel-Einfrieren verschont Apple-Apps im Prozessbaum eines Ziels | `SystemLidActions.swift` | BrowserOS startet Apples `PasswordManagerBrowserExtensionHelper` als Kind; Lilo hätte ihn mit eingefroren (Upstream-Fehler, Kandidat für R-F4) |
| Bridge-Typecheck nutzt nur eigene `@types` | `Lilo/Extensions/bridge-src/tsconfig.json` | ein `~/node_modules` mit `@types/mocha` brach `make bootstrap` (Kandidat für R-F4) |

## Bekannte rote Tests (umgebungsbedingt)

`PageSnapshotServiceRegionSelectionTests.testTheCaptureIsWhatWasSelectedOnAZoomedScrolledPage`, `AgentDevToolsTests.testCallRacingReleaseLeavesNoOverride`, `AgentDevToolsTests.testEmulationEndsWithTheTab` erwarten einen Retina-Hauptbildschirm (Faktor 2). Mit dem Samsung C49 (Faktor 1) als Hauptbildschirm sind sie rot, im ersten vollen Lauf (Retina) waren sie grün. Nicht vom Fork verursacht.
