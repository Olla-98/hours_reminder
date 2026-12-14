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

Daarnaast probeert de taak iedere 15 minuten opnieuw of er nog een controle
nodig is. Na een succesvolle controle wordt de week in de database opgeslagen.
Latere pogingen slaan afgeronde weken over en halen openstaande weken
chronologisch in. Per medewerker en week voorkomt de database dubbele
herinneringen. Bij tijdelijk geen netwerk, Simplicate-fout of andere
uitvoerfout wordt de week niet als afgerond gemarkeerd en probeert de taak het
later opnieuw.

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
bundle exec ruby -Itest test/weekly_hours_reminder_test.rb
```
