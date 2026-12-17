# Wekelijkse Simplicate-urenreminder

`hours_reminder` is een zelfstandige Ruby-applicatie die controleert of
medewerkers hun uren voor de vorige kalenderweek in Simplicate hebben
ingediend. Medewerkers bij wie een indiening ontbreekt, kunnen per e-mail een
herinnering ontvangen. De controle kan handmatig worden uitgevoerd of volgens
een vast schema worden ingepland.

## Wat de officiële documentatie bevestigt

- Simplicate-urenregistratie wordt gekoppeld aan project, dienst en urensoort:
  [Uren registreren in Simplicate](https://support.simplicate.nl/nl/articles/5109205-uren-registreren-in-simplicate).
- Medewerkers kunnen een urenweek indienen met de knop **Week X indienen**.
  Een week waarin na indiening nieuwe uren zijn geschreven, moet opnieuw worden
  ingediend:
  [Het controleren van uren](https://support.simplicate.nl/nl/articles/5800076-het-controleren-van-uren).
  Zet hiervoor in Simplicate bij **Instellingen → Uren → Controleren** de optie
  **Indienen uren door medewerker** aan. Deze app dient nooit zelf uren in;
  hij leest alleen de status en mailt medewerkers.
- De API v2 documenteert `GET /hours/submission` als het ophalen van de
  indienstatus voor een medewerker op een datum:
  [Simplicate API: hours submission status](https://developer.simplicate.com/docs/api/v2/reference/get-hours-submission).
- Medewerkers zijn op te halen via `GET /hrm/employee`:
  [Simplicate API: employees](https://developer.simplicate.com/docs/api/v2/reference/get-hrm-employee).
- API-toegang loopt uitsluitend via HTTPS en de headers
  `Authentication-Key` en `Authentication-Secret`. API-tokens worden beheerd
  onder **Algemene instellingen → API** in Simplicate en erven de rechten van
  de gebruiker die ze aanmaakt:
  [Simplicate API: getting started](https://developer.simplicate.com/docs/api/v2/getting_started).
  De API is rate-limited; deze app wacht minimaal 1,05 seconde tussen requests.

De urenstatus wordt opgehaald met `q[start_date]`, `q[end_date]` en
`q[employee_id]`. De applicatie accepteert alleen de statussen `submitted`,
`yet_to_turn_in`, `no_hours` en `no_registrations`. `no_registrations` wordt
voor de weekcontrole behandeld als `no_hours`; een week wordt alleen als
compleet beschouwd wanneer alle zeven dagstatussen `submitted`, `no_hours` of
`no_registrations` zijn. Per medewerker moet de API precies één statusregel
voor elk van de zeven dagen in de aangevraagde week teruggeven, met de juiste
medewerker-ID. Ontbrekende, dubbele, ongeldige of buiten de week vallende
regels stoppen de controle.

Een medewerker zonder geldig e-mailadres wordt wel op uren gecontroleerd.
Alleen het versturen van diens e-mail wordt overgeslagen en gemeld.

## Lokaal instellen en veilig testen

Vereisten: Ruby 4.0.7 en Bundler.

```sh
bundle install
cp .env.example .env
```

Vul in `.env` de Simplicate-subdomeinnaam en API-key/secret in. De API-account
heeft de benodigde leesrechten nodig. Het lokale `.env`-bestand bevat
toegangsgegevens en wordt niet opgenomen in versiebeheer.
De dry-run gebruikt alle medewerkers die Simplicate teruggeeft. Controleer de
getoonde e-mailadressen. `REMINDER_EMPLOYEE_IDS` is optioneel: leeg betekent
dat alle medewerkers met een ontbrekende urenindiening worden geselecteerd.
Vul voor een beperkte test een komma-gescheiden lijst met medewerker-ID's in.
ID's die niet in de Simplicate-medewerkerslijst voorkomen, veroorzaken een
configuratiefout.

Voer een controle uit voor de vorige week. `SEND_REMINDERS=false` (de
standaard) betekent dat e-mails alleen worden getoond als dry-run:

```sh
SEND_REMINDERS=false bundle exec ruby bin/send_weekly_reminders
```

Je kunt een specifieke week controleren door de maandagdatum op te geven:

```sh
SEND_REMINDERS=false bundle exec ruby bin/send_weekly_reminders --week-start 2026-11-02
```

E-mail staat standaard uit. Voor een gecontroleerde verzendtest zet je
`SEND_REMINDERS=true`, configureer je de SMTP-instellingen en beperk je de
ontvangers tijdelijk met `REMINDER_EMPLOYEE_IDS` tot een testmedewerker van
wie je het e-mailadres beheert. Gebruik voor die test een aparte
`DATABASE_PATH`, zodat de testverzending de normale verzendregistratie niet
beïnvloedt. Voor normaal gebruik laat je `REMINDER_EMPLOYEE_IDS` leeg; dan
worden alle medewerkers met een ontbrekende indiening gemaild. De database
voorkomt dubbele herinneringen per medewerker en week.

## Wekelijks automatisch uitvoeren op macOS

Er staat een LaunchAgent-template in
`config/launchd/com.olla98.hours-reminder.plist`. Het voorbeeld voert de
controle iedere maandag om 08:30 uur uit in `Europe/Amsterdam`, in de
ingelogde gebruikerssessie. Pas de tijd aan als de afgesproken deadline
anders is.

Na een succesvolle controle wordt de week in de database opgeslagen. Latere
controles slaan afgeronde weken over en halen openstaande weken chronologisch
in. Per medewerker en week voorkomt de database dubbele herinneringen. Bij
een fout wordt de week niet als afgerond gemarkeerd; start de controle
handmatig opnieuw of wacht tot de volgende geplande uitvoering.

Bij de allereerste installatie weet de app niet hoe ver terug hij moet
controleren. Geef daarom eenmalig de oudste gemiste maandag op; de app
controleert die week tot en met de vorige volledige week en slaat succesvolle
controles op:

```sh
SEND_REMINDERS=true bundle exec ruby bin/send_weekly_reminders --from-week-start 2026-11-02
```

Dit kan meerdere echte herinneringen versturen. Controleer eerst de datum en
ontvangers. Daarna haalt de LaunchAgent gemiste weken automatisch in vanaf de
opgeslagen controlehistorie.

1. Voer eerst handmatig een dry-run uit en controleer de ontvangers.
2. Voer de volgende commando's uit vanuit de repositoryhoofdmap. Maak de
   LaunchAgents-map aan en kopieer de plist:

   ```sh
   mkdir -p "$HOME/Library/LaunchAgents"
   cp config/launchd/com.olla98.hours-reminder.plist "$HOME/Library/LaunchAgents/"
   /usr/libexec/PlistBuddy -c "Set :WorkingDirectory $PWD" \
     "$HOME/Library/LaunchAgents/com.olla98.hours-reminder.plist"
   ```

   Het commando vult het huidige projectpad in de gekopieerde plist in. Het
   template in de repository blijft daardoor overdraagbaar.
3. Controleer het bestand en laad de taak:

   ```sh
   plutil -lint "$HOME/Library/LaunchAgents/com.olla98.hours-reminder.plist"
   launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.olla98.hours-reminder.plist"
   ```

De taak gebruikt dezelfde `.env` en persistente `DATABASE_PATH` als de
handmatige uitvoering. E-mail blijft uit tenzij `SEND_REMINDERS=true` is
ingesteld. De logbestanden staan standaard in `/tmp/`. Een LaunchAgent draait
alleen wanneer de gebruiker is ingelogd. Op een server moet de beheerder een
equivalente scheduler configureren die hetzelfde commando vanuit deze map
start.

De taak kan worden uitgeschakeld met:

```sh
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.olla98.hours-reminder.plist"
```

## Tests

```sh
bundle exec ruby -Itest -e 'Dir["test/*_test.rb"].each { |file| require_relative file }'
```

## Lokaal dashboard

Na `bundle install` kan het dashboard lokaal worden gestart:

```sh
bundle exec ruby bin/dashboard
```

Open daarna [http://127.0.0.1:4567](http://127.0.0.1:4567). Het dashboard
toont na de eerste aanmelding de actuele week en start de live controle op de
achtergrond. De pagina zelf opent direct; vanwege Simplicate's rate-limit kan
de controle langer duren. Het dashboard toont de voortgang.

Een gewone paginaverversing en het kiezen/bekijken van een andere week doen
geen Simplicate-aanvraag. De laatst opgehaalde resultaten worden per week in
SQLite bewaard. Alleen de eerste aanmelding en een klik op **Controle
uitvoeren** halen nieuwe weekstatussen op. De medewerkerslijst die tijdens de
code-aanvraag is opgehaald, wordt voor de eerste controle na aanmelden
hergebruikt. Een expliciete week- of periodecontrole haalt ook een actuele
medewerkerslijst op.

Gebruik de kalenderknop in **Weekoverzicht**: kies één datum voor de
bijbehorende maandag-zondagweek, of kies een begin- en einddatum voor meerdere
weken. Dezelfde **Controle uitvoeren**-knop voert beide controles uit.
Openstaande uren voor een periode verschijnen in dezelfde resultatenlijst,
per medewerker en week.

**Testmodus (geen e-mails versturen)** staat standaard aan en geldt ook voor
een periode. Zet deze uit om per medewerker en open week een herinnering te
versturen; de app vraagt dan eerst om bevestiging en vereist een geldige
SMTP-configuratie. Iedere e-mail noemt de week waarop die betrekking heeft.
SQLite voorkomt dubbele herinneringen per medewerker en week.

De controle draait op de achtergrond; de pagina wordt alleen bijgewerkt zolang
die controle actief is. Dit bijwerken leest lokale resultaten en roept
Simplicate niet opnieuw aan.

De knop **Planning opslaan** past de dag en tijd in de geïnstalleerde macOS LaunchAgent
aan en herlaadt de taak direct. De LaunchAgent moet hiervoor eerst zijn
geïnstalleerd volgens de stappen hierboven.

Het dashboard bindt standaard alleen aan localhost; wijzig
`DASHBOARD_HOST` niet naar een publiek adres zonder eerst
toegangsbeveiliging in te stellen. De host en poort kunnen met `DASHBOARD_HOST`
en `DASHBOARD_PORT` worden aangepast.

### Dashboardaanmelding

Iedereen met een werkmailadres dat als medewerker in Simplicate staat kan een
eenmalige code aanvragen. De code wordt via de ingestelde SMTP-server naar dat
adres gestuurd en verloopt na 10 minuten; een dashboardaanmelding verloopt na
8 uur. Alleen adressen die daadwerkelijk bij een medewerker in Simplicate
staan, krijgen een code. Er is geen beheerdersallowlist nodig.

**Tijdelijke toegangsbeperking:** iedere geverifieerde medewerker kan het
volledige overzicht van medewerkers, e-mailadressen en urenstatussen zien.
Gebruik dit daarom alleen lokaal of in een vertrouwde omgeving totdat
beheerder- en medewerkersrechten apart zijn ingericht.

De dashboard maakt bij de eerste start automatisch een lokale geheime sleutel
aan in `var/dashboard_session_secret`, zodat sessies serverherstarts overleven.
Voor meerdere serverprocessen stel je dezelfde `DASHBOARD_SESSION_SECRET` in
op ieder proces, gegenereerd met:

```sh
ruby -rsecurerandom -e 'puts SecureRandom.hex(64)'
```

Bij toegang via HTTPS zet je `DASHBOARD_COOKIE_SECURE=true`. Stel de dashboard
nooit publiek beschikbaar via onbeveiligd HTTP.
