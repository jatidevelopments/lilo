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

## Rest-Fixes aus dem Phase-1-Prüflauf (10.12.)

| Was | Wo | Warum |
|---|---|---|
| „Privat“ und „Arbeit“ beim normalen Start vorbereiten | `BrowserContext.swift`, `JanisAgentPhaseOneTests.swift` | Standard-Testkontexte behalten ihre Upstream-Profile und Spaces. Janis-Tests aktivieren die Einrichtung explizit. |
| MCP-Freigabe ohne Fenster und unbekannte Werkzeuge | `AgentMCP.swift` | Die Meldung nennt wieder die Benachrichtigung oder den unbekannten Werkzeugnamen. Fehlercode und nächster Schritt bleiben im Ergebnis. |
| Stop Agents schließt alle Verbindungen | `AgentControl.swift`, `JanisAgentPhaseOneTests.swift` | Leerlaufende Verbindungen schließen sofort. Laufende Aufrufe können beim Stopp zuerst ihr Fehlerergebnis senden. |
| Lokalisierung und Werkzeugreferenz | native Kataloge, `JanisAgentPolicy.swift`, `docs-site/tests/generate.test.mjs`, französische MCP-Referenz | Beide nächsten Schritte sind in allen Katalogen vorhanden. Die Referenz und ihre Tests erfassen `tabs_list` als 35. Werkzeug. |

## Bekannte rote Tests (umgebungsbedingt)

`PageSnapshotServiceRegionSelectionTests.testTheCaptureIsWhatWasSelectedOnAZoomedScrolledPage`, `AgentDevToolsTests.testCallRacingReleaseLeavesNoOverride`, `AgentDevToolsTests.testEmulationEndsWithTheTab` erwarten einen Retina-Hauptbildschirm (Faktor 2). Mit dem Samsung C49 (Faktor 1) als Hauptbildschirm sind sie rot, im ersten vollen Lauf (Retina) waren sie grün. Die Beobachtung stammt vom Stand vor Phase 1 (Commit `046e4a75`). Im gezielten Phase-1-Lauf meldeten die beiden DevTools-Tests zusätzlich aktive Inspector-Overrides nach dem Loslassen. Beide lesen den Ausgangsfaktor dynamisch. Insbesondere das weiterhin aktive Print-Medium und die offene Inspector-Verbindung sind eigene Release-Regressionen.

## Phase 1 · Profile, Agentenrechte und Stopp

| Änderung | Dateien | Anforderung |
|---|---|---|
| Vorhandene Default-Profil-ID beibehalten, Arbeit mit eigener gespeicherter Profil-ID und eigenem Space anlegen | `BrowserContext.swift`, `AgentProfiles.swift` | R-B2 |
| Wegwerf-Tabs je Verbindung im vorhandenen In-Memory-Space führen. Trennung und Reset verwerfen den ganzen Space. Profilwechsel wählt den Zielbereich für neue Tabs | `AgentFolders.swift`, `AgentControl.swift`, `AgentProfiles.swift` | R-B2 |
| Vollständige Werkzeugtabelle und Prüfung vor Dispatch. Freigabe an Tab, Aktion, Frame und Dokument binden, auch bei gleicher URL nach Reload | `JanisAgentPolicy.swift`, `AgentTools.swift`, `AgentInteractionTools.swift`, `AgentControl.swift` | R-X1, R-A3 |
| Cookie-Zugriff an den tatsächlichen Wegwerf-Store binden. CDP-Freigabeliste für geschützte Profile, keine rohen CDP-Events, Cookie-Header vor JSON und HAR filtern | `AgentDevTools.swift`, `AgentInspector.js`, `JanisAgentPolicy.swift` | R-X2 |
| MCP-Kennzeichnung für Seiteninhalt, einschließlich zusammengesetzter Ergebnisse | `AgentMCP.swift`, `AgentTools.swift` | R-X3 |
| Gemeinsame gefilterte Sicht und `tabs_list`. Ganzer Browser für Claude Code und Codex. Pro verbundenem Programm im Space-Menü umschaltbar | `AgentFolders.swift`, `AgentTools.swift`, `MainWindowController+ContextMenus.swift` | R-A1 |
| Stopp für laufende und neue Werkzeuge. Aktionslog mit Abschlusszeit, Fehlercode, Freigabe und Profil. Browserkonfiguration meldet obligatorische Freigaben | `AgentControl.swift`, `AgentMCP.swift`, `AgentActionLog.swift`, `AgentBrowserConfig.swift` | R-A3, R-A4 |
| Fehler-Enum im MCP-Metadatenschema und lokalisierter nächster Schritt. 15 Sprachkataloge, Referenzgenerator, Release-Notiz, XCTest-Datei und Projektgenerator aktualisiert | `JanisAgentPolicy.swift`, `AgentMCP.swift`, `lilo-ui/src/lib/i18n/locales/`, `docs-site/scripts/mcp-tools.json`, `Lilo.xcodeproj/project.pbxproj`, `JanisAgentPhaseOneTests.swift` | §2.4, §6 |

Upstream-Befund: `agentsProfileId()` legte ein persistentes Agentenprofil an. `wipeAgentsProfile()` leerte dessen WebKit-Speicher und Verlauf beim Aktivieren und nach der letzten Nutzung. `agentSpace(in:)` teilte einen Agents-Space je Profil über Aufgabenordner. Die schon vorhandene Option `isolatedSpace(for:create:)` verwendete dagegen einen nicht persistierten Space mit In-Memory-WebKit-Speicher. Phase 1 nutzt diesen Pfad für Standard-Agententabs.

Offene Abnahme: Privates Lesen über DOM-Werkzeuge und ausdrücklich adressierte Frames, private Eingaben über Formularfelder, Referenzklick und dokumentgebundenes JavaScript. Werkzeuge ohne sichere Dokumentbindung werden im persönlichen Profil nach der Freigabe abgewiesen. Automatisches Erkennen einer abgelaufenen Arbeitsanmeldung fehlt. Neustart-Persistenz, alle Bestands-XCTest-Klassen, reale MCP-Nutzung und Latenzbudget bleiben für Claudes Prüflauf offen.

## Phase 1, Nachprüfung

- Erkannte Folgen in Privat liefern `needs_user` mit manuellem nächsten Schritt. Der Klassifikator läuft vor der R3-Frage und bei dokumentgebundenen DOM-Eingaben erneut vor dem Zugriff.
- R2 merkt Freigaben pro Verbindung und Origin. Ablehnung, Trennung und Stopp entwerten sie. R3 bleibt eine Freigabe je Aktion.
- Werkzeugfehler geben den nächsten Schritt ausschließlich in `lilo/nextStep` aus. Batch und Run geben den nächsten Schritt des fehlgeschlagenen Werkzeugs weiter.
- Die Vorbereitung von Arbeit und das Umbenennen von Default protokollieren Startfehler. Ein nicht verfügbares Arbeitsprofil liefert bei der Auswahl `unsupported`.
- R-B2 F1 bleibt Teil des Agentenablaufs gemäß aktualisierter Spec. Lilo öffnet dafür keinen Login-Tab.
- Neue Regressionen decken Wechsel von Dokument, Frame und Space, Privat-Sperre, R2-Freigaben, HttpOnly-Routen samt HAR und Wiederöffnung des Arbeits-Datenspeichers ab.

### Angepasste Bestandstests

- `AgentToolTestCase`: Der Space kommt aus der Verbindung. Die Fixture kann Privat oder Arbeit für neue Tabs auswählen.
- `AgentFoldersTests.folderName`: Ordner mehrerer Verbindungen werden in ihren jeweiligen Spaces gesucht.
- `AgentFoldersTests.testAgentsSpaceStartsCleanEachRun`: Die neue Verbindung baut einen eigenen Space auf.
- `AgentFoldersTests.testNewConnectionsDoNotCleanAnotherConnectionsFolders`: Eine weitere Verbindung darf aktive Wegwerf-Ordner nicht bereinigen.
- `AgentFoldersTests.testResetDropsOnlyTheCallersDisposableSpace`: Ein Reset berührt weder Privat noch andere Wegwerf-Spaces.
- `AgentFoldersTests.testIdleResetDoesNotWaitForAnActiveConnection`: Ein aktiver Nachbar blockiert den Reset nicht.
- `AgentFoldersTests.testResetWithLegacyWaitParameterCompletesWithOtherTabsOpen`: Der alte Warteparameter beeinflusst fremde Tabs nicht.
- `AgentFoldersTests.testAnAgentWhoseFolderTheUserDeletedDoesNotHoldTheProfile`: Die Fixture löscht den Ordner im Space des anderen Agenten.
- `AgentFoldersTests.testTheFirstAgentOfARunClosesBlankTabsLeftInTheAgentsSpace`: Altbestand wird in einem expliziten Legacy-Space angelegt.
- `AgentFoldersTests.testLegacyCleanupPreservesUserFolders`: Die Legacy-Bereinigung unterscheidet weiterhin Nutzer- und Agentenordner.
- `AgentFoldersTests.testResetRefusedInAUserProfile`: Der Fehlervertrag wird über `unsupported` geprüft.
- `AgentFoldersTests.testClosedTabReportsNotFound`: Der Fehlervertrag wird über `not_found` geprüft.
- `AgentFoldersTests.testHandedTabJoinsFolder`: Die Übergabe findet im selben Profil statt.
- `AgentFoldersTests.testTabMovedOutOfFolderIsNoLongerVisibleAndShowsItsOwnDialogs`: Ein aus dem Ordner verschobener Tab wird wieder freigegeben. Sein Wegwerf-Speicher lebt bis zur Trennung (§2.1, R-A1).
- `AgentFoldersTests.testAFolderTheUserMovesToTheirSpaceFillsTheWindowAgainWithoutAnAgentCall`: Neuer Tab nach der Profilwahl, danach Verschieben im selben Profil.
- `AgentFoldersTests.testABridgeThatReconnectsStartsWithNoDisposableTabs`: Wiederverbindung bekommt keine alten Tabs oder Viewports.
- `AgentFoldersTests.testAnAgentRelaunchedThroughANewLauncherStartsWithNoDisposableTabs`: Gleiche Signatur stellt Wegwerf-Tabs nicht wieder her.
- `AgentFoldersTests.testAgentConnectingAgainBeforeItsOldConnectionClosesStartsWithNoDisposableTabs`: Auch überlappende Verbindungen übertragen keine Wegwerf-Tabs.
- `AgentFoldersTests.testTabClosedWithItsConversationSaysWhy`: Ein Tab der beendeten Verbindung meldet `not_found`.
- `AgentFoldersTests.testTwoAgentsWorkInDifferentProfilesAtOnce`: Nur der persistente Agenten-Space wird in den Einstellungen registriert.
- `AgentFoldersTests.testSwitchingProfileLeavesBothDisposableTabsInPlace`: Profilwahl bestimmt ausschließlich neue Tabs.
- `AgentFoldersTests.testDeletingAProfileSendsItsAgentsBackToTheAgentsProfile`: Die Fixture erzeugt den Testtab erst im ausgewählten Profil.
- `AgentFoldersTests.testSwitchingToAUserProfileAsksOnceAndSelectsNewTabs`: Profilfreigabe bleibt gespeichert, der bestehende Tab bleibt am ursprünglichen Ort.
- `AgentFoldersTests.testLastAgentLeavingDropsItsDisposableSpace`: Die Trennung verwirft den Space statt einen gemeinsamen persistenten Speicher zu leeren.
- `AgentFoldersTests.testTheWipeLeavesAUserProfilesAgentsSpaceAlone`: Website-Speicher wird im neu geöffneten Tab des ausgewählten Profils gesetzt.
- `AgentFoldersTests.testDisposableTabsShareCookiesWithinOneConnectionAndLeaveWithIt`: Normale und explizit isolierte Wegwerf-Tabs derselben Verbindung teilen den Speicher.
- `AgentFoldersTests.testClosingTheLastIsolatedTabKeepsTheConnectionsStore`: Der Store lebt bis Trennung, Reset oder Stopp weiter.
- `AgentFoldersTests.testAgentLeavingDropsDisposableTabsEvenWhenShown`: Auch sichtbare Wegwerf-Tabs gehen bei Trennung verloren.
- `AgentFoldersTests.testAgentsSpaceStaysLastAfterANewSpace`: Die Position des Legacy-Space wird am persistenten Space geprüft.
- `AgentIsolationTests.testAnotherConnectionsDisposableTabStaysOffLimitsInWholeBrowserMode`: Ein fremder Wegwerf-Space bleibt auch im Modus Ganzer Browser verborgen.
- `AgentIsolationTests.testEightAgentsWorkAtOnceEachInItsOwnGroup`: Acht Verbindungen bekommen acht Spaces statt acht Ordner in einem Space.
- `AgentFetchRunTests.testDisposableAndWorkPostBothAsk`: Der Schreib-Request fragt in beiden Profilen, der Work-Tab entsteht nach der Profilwahl.
- `AgentFetchRunTests.testAFailedWriteMayHaveReachedTheSiteAndAFailedReadDidNot`: Test erlaubt den POST und prüft das strukturierte Feld `lilo/possibleCommit`.
- `AgentFetchRunTests.testFetchSendsAScalarBodyAsJSON`: Die Fixture bestätigt beide POSTs.
- `AgentDevToolsTests.testEmulateAfterProfileSwitchTargetsTheNewWorkTab`: Emulation trifft einen neu geöffneten Arbeits-Tab.
- `AgentApprovalTests.testAlwaysAllowedSiteDoesNotBypassTheConsequentialGate`: Gespeicherte Ausnahmen unterdrücken die Folgenfrage nicht.
- `AgentApprovalTests.testLegacyPreferenceDoesNotDisableTheConsequentialGate`: Die alte globale Einstellung unterdrückt die Folgenfrage nicht.
- `AgentClientPermissionsTests.testLegacyClientRulesDoNotBypassTheConsequentialGate`: Dauer- und Website-Ausnahmen unterdrücken die Folgenfrage nicht.
- `AgentClientPermissionsTests.testAppPermissionDoesNotBypassTheGateAndRevocationClearsIt`: Die App-Ausnahme unterdrückt die Folgenfrage nicht, Widerruf löscht sie weiterhin.
- `AgentComputerToolTests.testAClickWaitsForTheRequestItStartedThenNamesOneStillRunning`: Neutrales Steuerelement hält die Netzwerk-Fixture unabhängig von der Folgenfrage.
- `AgentCaptureTests.testToolsAreListed`: Die Liste enthält das in Phase 1 veröffentlichte `tabs_list`.


### Rest-Fixes nach dem ersten gezielten Lauf

- Ordner-Release und Verbindungstrennung räumen Inspector, gehaltene Requests, Cursor, Rahmen und Dialoge auf. Ein leerer Wegwerf-Space bleibt bis zur Trennung, zum Reset oder zum Stopp erhalten (§2.1, R-B2, R-A1).
- Geparkte Tabs warten vor dem nächsten Werkzeug auf WebKits Sichtbarkeitswechsel (R-B4). GIF-Aufnahmen verwenden den bereits gerenderten Stand ohne Warten auf ein Bildschirm-Update.
- Unbekannte Werkzeuge werden vor der Ausführung abgewiesen. Überlappungswarnungen bleiben auch bei Fehlerantworten erhalten (R-A4).
- `AgentBrowserConfigTests.testEveryAllowlistedKeySerializes`: `Disposable` ist der Standard (§2.1, R-B2), erkannte Folgen erfordern Freigabe und melden daher `askBeforeActions: true` (§2.2, R-A3).
- `AgentComputerToolTests.testStoppedAgentRunsNoFurtherActions`: Der Test prüft den Klick-Zähler in einem Arbeitstab, weil dessen Speicher den Stopp überlebt (§2.1, R-A4).
- `AgentFetchRunTests.testRunHandsToolErrorsToTheProgram`: Unbekannte und nicht sichtbare Ziel-Tabs nutzen dieselbe neutrale Meldung. Die Fehlerweitergabe an das Programm bleibt Prüfgegenstand (§2.1, §2.4, R-A1).
- `AgentApprovalTests.testAConversationsRowTurnsAmberWhileItsAgentsQuestionWaits`: Die Fixture kennzeichnet den Gesprächs-Space ausdrücklich als Arbeit, wo die Folgenfrage zulässig ist (§2.2, R-A3).
- `JanisAgentPhaseOneTests.testReplacingTheApprovedFrameConflicts`: Die Fixture wartet vor der ersten Freigabe auf das geladene Haupt- und Kinddokument (§2.2).
- Claude, 10.12.: `testPrivateReadGrantsAreScopedToOriginAndConnection` wartet vor dem Lesen auf geladene Dokumente (ein später Commit ersetzt das freigegebene Dokument korrekt mit `conflict`); `testPerProgramScopeAndActionLog` erwartet für ein unbekanntes Werkzeug keine Logzeile mehr (upstream: ein nie gelaufenes Werkzeug schreibt nichts).

## Phase 2 · Teilstand vor dem ersten Build

- Der BrowserOS-Scanner verwendet die lokal bestätigte Bundle-ID `com.browseros.BrowserOS`, den Chromium-Profilstamm `~/Library/Application Support/BrowserOS` und den Schlüsselbund-Dienst `BrowserOS Safe Storage`. BrowserOS-Importe landen in einem eigenen Space im persönlichen Standardprofil. Übersprungene partitionierte und nicht entschlüsselbare Chromium-Cookies werden im Bericht mitgezählt.
- `page_pdf` verwendet WebKits AppKit-Druckoperation ohne Dialog, mit A4-Papier und Ausgabe unter `Downloads/lilo`. Die Werkzeugdokumentation führt 36 Werkzeuge.
- Die pauschale Schreibsperre außerhalb des eigenen Bereichs entfällt. Privates Lesen und unterstützte Eingaben bleiben an Dokument und Freigabe gebunden. Die Folgen- und Cookie-Sperren gelten weiter.
- Element-Refs tragen eine Dokumentgeneration. Nach einer Neuladung kann ein alter Ref kein Element des neuen Dokuments adressieren. Beim Lesen eines verworfenen Tabs wartet Lilo auf das wiederhergestellte Dokument.
- Offen bleiben Schreibkoordination, Ordnen mit Batch-Undo, Sicherungspunkte, YAML-Regeln, der Download-MCP-Pfad sowie weitere Falltests und die Live-Abnahmen. Für BrowserOS fehlt der Archivpfad für alte Tabs.

## Phase 2b · Schreibkoordination

- `SessionPersistenceCoordinator` reserviert beim Space-Wechsel eines Tabs oder Ordners Quelle und Ziel. Der Batch-Schreibpfad nutzt dieselbe Koordination.
- Je Profil speichert SQLite die Space-Revisionen und die Vorzustände eines Batches in derselben Transaktion wie die Tab-Bäume. Der synchrone GRDB-Aufruf kehrt nach dem Commit zurück. Für Struktur-Batches synchronisiert SQLite den WAL beim Commit mit `synchronous=FULL`. Normale Sitzungssicherungen behalten Lilos bisherige Einstellung.
- Die Sidebar meldet Drag-Beginn und Drag-Ende. Der Batch-Schreibpfad wartet bis zu zehn Sekunden und prüft danach die Revision im Speicher und in SQLite. Der Wiederöffnungstest vergleicht 30 Tabs in vier Space-Tab-Bäumen nach erzwungenem Rollback und Commit.

## Phase 2 · Ordnen-Werkzeuge (R-A2)

- Die BrowserOS-Zeile in der englischen und französischen Importreferenz ergänzt die Scanner-Änderung aus `64aba03c`.
- F2 hält zwei Verbindungen nach ihrer Planung am Sidebar-Drag an. Nach der Freigabe bestätigt genau eine ihren Batch und die andere erhält die Aufforderung, die Tab-Liste zu laden.
- `batch_undo` prüft die Verbindung, stellt den vorherigen Baum wieder her und entfernt Archiveinträge aus dem ursprünglichen Batch. Änderungen am Baum eines betroffenen Space führen zu einem Konflikt.
- `structure_batch` plant `steps` in Reihenfolge und veröffentlicht gemeinsam gespeicherte Änderungen unter einer Batch-ID. Einzelwerkzeuge verwenden denselben Planer.
- `tabs_archive` speichert Archiveinträge und Tab-Entfernung in derselben Profiltransaktion. Das Journal liefert die Einträge an das bestehende JSON-Archiv und wiederholt ausstehende Lieferungen beim Start anhand der Eintrags-ID.

- `tabs_move` speichert Quell- und Ziel-Spaces desselben Profils in einer Transaktion und verwendet die native Tab-Verschiebung.
- `space_create` entfällt: Die Koordination erfasst Tab-Zustände in der Profildatenbank, während Space-Metadaten separat gespeichert werden.
- `folder_create`, `folder_rename` und `folder_delete` verwenden die nativen Ordnerbefehle mit transaktionaler Speicherung. Löschen setzt einen leeren Ordner voraus.
- `tabs_close` speichert eine Tab-Liste desselben Profils in einer Transaktion und verwendet den nativen Aufräumpfad für sichtbare Tabs.
- `tabs_dedupe` verwendet dieselbe transaktionale Tab-Schließung, vergleicht URLs ohne Fragment und erhält geschützte Tabs.

### R-S2 · Sicherungspunkte

Dauerhafte Profile speichern ihren Strukturstand in SQLite, mit 48 Stunden Aufbewahrung und automatischer Sicherung im Zehnminutentakt. Im Menü „Verlauf“ lässt sich ein Sicherungspunkt anhand seines Zeitstempels auswählen. MCP bietet `checkpoint_create`, `checkpoint_list` und `checkpoint_restore`. Die Wiederherstellung verwendet den Struktur-Batch einschließlich Archiv und Undo. Spaces, die nach dem Sicherungspunkt entstanden sind, bleiben erhalten. Bei inzwischen in andere Spaces verschobenen Tab-IDs, geschützten Ordnern mit Änderungen oder nicht archivierbaren Tabs meldet die Wiederherstellung einen Konflikt.

### R-S1 · Sortier-Regeln

Datei: `~/.config/lilo-janis/rules.yaml`. Das Repo enthält keinen Swift-YAML-Parser. Daher liest der Fork eine kleine YAML-Teilmenge ohne neue Abhängigkeit: eine geordnete Liste, zwei Leerzeichen für Folgefelder und doppelt zitierte Werte. Leerzeilen und ganze Kommentarzeilen sind erlaubt.

```yaml
- url: "*.ryla.ai"
  space: "RYLA"
  folder: "App"
```

`url` vergleicht den Host, bei einem Muster mit `://` die ganze URL. `title` vergleicht den Titel. `*` ist ein Platzhalter, beide Felder müssen bei gemeinsamer Angabe passen. Die erste passende Regel gewinnt. `rules_explain` zeigt alle Treffer in Dateireihenfolge und die Auswahl. Eine ungültige Datei meldet ihre Zeile und lässt den letzten gültigen Stand für Erklärungen im Speicher. Automatik und `rules_apply` pausieren bei einem Dateifehler. Zielnamen müssen im selben Profil eindeutig sein.

- R-D2: `download` nutzt den WebKit-Download des Zielprofils, meldet den Fortschritt im Downloadbereich und liefert Pfad, ID, Status, Größe und SHA-256. Kollisionen erhalten ab `-2` einen Suffix.

- R-B4-F1: Agententest liest einen verworfenen Tab über sein neu aufgebautes Dokument.

- R-B1-F3: BrowserOS öffnet die neueste Sitzung und legt ältere, dort nicht mehr offene URLs im vorhandenen Tab-Archiv ab.

- R-B1-F1: Bei abgelehntem Schlüsselbundzugriff zeigt der Teilimport einen lokalisierten Wiederholhinweis.

- R-B3: Sicherungspunkte enthalten Space-Metadaten. Bei unlesbaren Tab-Daten wird der letzte verfügbare Stand atomar wiederhergestellt, der beschädigte Datensatz bleibt in Quarantäne und Lilo zeigt die Uhrzeit an.

## Phase 2 · Nach dem ersten Testlauf

- Die MCP-Liste führt 52 Werkzeuge. `tabs_close_mcp` bleibt der vorhandene Einzelaufruf. `tabs_close` schließt mehrere Tabs als einen dauerhaften Batch und meldet ungespeicherte Eingaben oder registrierte Beforeunload-Handler vor dem Commit. Die neuen Meldungen stehen in allen 15 Sprachkatalogen.
- Undo prüft die aktuelle Ordnerfreigabe. Checkpoints gleichen offene Tabs über dauerhafte Spaces desselben Profils zuerst nach ID, dann nach URL ab. Die automatische Sicherung ist an der Zehn-Minuten-Grenze wieder fällig. Bei fehlerhafter `rules.yaml` bleibt der letzte gültige Stand aktiv und die Warnung nennt die Zeile.
- Die Archivzustellung synchronisiert Datei und Verzeichnis vor dem Entfernen des SQLite-Journaleintrags. Schlägt die Zustellung fehl, bleibt der Batch bestätigt und meldet `archivePending`. Bei Undo liefert das Journal auch die durch das Space-Limit verdrängten Archiveinträge aus.
- Downloads im persönlichen Profil bleiben an die genehmigte Origin gebunden. WebKit- und URLSession-Downloads teilen Zielpfadreservierungen über Profile hinweg. Agenten-Dateinamen müssen eine einzelne Pfadkomponente sein. Abbruchtest und Profilkonflikttest prüfen geschriebene Bytes beziehungsweise überlappende Downloads.
- Die Tests zum Verwerfen und Deduplizieren verwenden einen Hintergrund-Tab beziehungsweise dauerhafte URLs ohne Navigation. Beim PDF zeigte das xcresult einen Timeout nach 120 Sekunden. Der Spindump enthält keine Samples, und der Druckcode ist gegenüber der Phase-1-Implementierung unverändert. Der PDF-Test aktiviert den Tab jetzt vor dem Druck explizit in einem Fenster. Der zentrale Lauf prüft, ob der Timeout damit entfällt.

## Phase 3a

- Reports status and comments use checked SQLite transactions on the existing index. Comment retries reuse a negative operation ID.
- File → Open Reports Document opens an indexed PDF or HTML in a persistent document tab. The header shows status, version, comments and any existing share link.

## Phase 3b · Reports

- R-R2: Cmd+T zeigt Treffer aus dem Reports-FTS-Index und öffnet sie als Dokument-Tabs.
- R-R3: Fünf Reports-Werkzeuge nutzen die CLI-Trefferreihenfolge und die bestehende Schreibschicht. Statusänderungen und Kommentare brauchen eine einmalige Bestätigung. Neue Versionen veröffentlicht Reports.app.
- R-R4: Lilo liest und schreibt das vorhandene Reports-Schema. Ein SQLite-Fixture prüft Status und Kommentare in beiden Richtungen mit den Abfragen der CLI.

- Phase 4 R-N1 adds a native Vault note editor with separate drafts and coordinated, conflict-checked saves. Set `janisVaultRoot` to an absolute path to use a different Vault.
- Phase 4 R-N2 adds Vault search, read and approved create or append tools with operation UUIDs for retries.
- Phase 4 R-N3 shows matching Vault notes in Command-T and opens them directly as document tabs.
- Phase 4 R-A5 exposes the visible browser context and ten recent visits from non-private Spaces.
- Phase 4 R-S3 adds an opt-in Space setting that closes eligible duplicate tabs in an undoable batch when a new tab opens.
