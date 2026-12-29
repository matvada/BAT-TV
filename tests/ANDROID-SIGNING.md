# Firma stabile Android e OAuth YouTube

## Scopo
L'APK ufficiale usa una chiave PKCS12 conservata dal proprietario, distinta dalla chiave debug effimera. La pubblicazione si blocca se i secret non sono disponibili o se la firma non corrisponde all'impronta SHA-1 registrata. Non occorre caricare chiavi private nel repository.

## Prima configurazione (proprietario del repository)
Verificare innanzitutto se esiste già una chiave di produzione recuperabile. Non sostituire una chiave funzionante. Il formato previsto è PKCS12, alias `battv`, unica password per archivio e chiave. Se occorre migrare una chiave esistente, mantenere il certificato e la chiave originali. Se non esiste una chiave recuperabile, generarne una una sola volta sul computer fidato del proprietario, fuori dal repository (JDK 17 o successivo):

```sh
keytool -genkeypair -storetype PKCS12 -keyalg RSA -keysize 3072 -validity 10000 -alias battv -dname "CN=BAT TV" -keystore battv-release.p12
keytool -list -v -alias battv -keystore battv-release.p12
```

Scegliere una password robusta al prompt. Conservare una copia cifrata del keystore e la password in un luogo separato e sicuro. La firma stabile è necessaria anche per gli aggiornamenti futuri: non rigenerarla a ogni build.

Con GitHub CLI autenticata come amministratore del repository, caricare il file codificato e la password direttamente nei repository secrets (non nella chat o in un commit). Base64 è codifica, non cifratura.

macOS/Linux:
```sh
base64 < battv-release.p12 | gh secret set BAT_ANDROID_KEYSTORE_BASE64 --repo matvada/BAT-TV
gh secret set BAT_ANDROID_KEYSTORE_PASSWORD --repo matvada/BAT-TV
```

Windows PowerShell:
```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path .\battv-release.p12).Path)) | gh secret set BAT_ANDROID_KEYSTORE_BASE64 --repo matvada/BAT-TV
gh secret set BAT_ANDROID_KEYSTORE_PASSWORD --repo matvada/BAT-TV
```

Al secondo comando inserire la password al prompt. Non inserirla nella riga di comando.

In Settings > Secrets and variables > Actions > Variables impostare `BAT_ANDROID_SIGNING_SHA1` con il valore SHA-1 del certificato mostrato da keytool (non SHA-256). Il valore pubblico può essere anche impostato con `gh variable set BAT_ANDROID_SIGNING_SHA1 --repo matvada/BAT-TV` al prompt.

## Google Auth Platform
Nel progetto Google Cloud `bat-tv`, creare client OAuth di tipo Android:
- Nome: BAT TV Android
- Nome pacchetto: `it.battv.app`
- Impronta SHA-1: la stessa della variabile `BAT_ANDROID_SIGNING_SHA1`.

Non registrare il certificato effimero dei runner CI come certificato di produzione.
Per iPhone, creare un client iOS per `it.courtside.camera`, impostare l'ID client pubblico nella repository variable `BAT_YOUTUBE_IOS_CLIENT_ID`. Il workflow già configura il callback a partire da questo ID. Verificare su un iPhone installato via SideStore, inclusi callback e identificativo effettivo dopo firma.

## Migrazione e verifica
- Le APK debug precedenti possono avere una firma diversa. Se il certificato non coincide, Android rifiuta l'aggiornamento in-place. Conservare eventuali impostazioni/dati prima di disinstallare la vecchia app e installare la nuova. Non disinstallare durante una diretta.
- La CI delle PR prova la firma con un certificato temporaneo e non pubblica né carica l'APK di prova release; l'APK debug rimane un artefatto di test.
- Il workflow ufficiale richiede la firma stabile, verifica l'impronta con apksigner e non può pubblicare un APK non corrispondente. Non eseguire il workflow ufficiale senza autorizzazione esplicita.
- Dopo il primo APK firmato, provare installazione e OAuth su un dispositivo fisico; dopo il secondo, verificare aggiornamento senza disinstallare. Non considerare la verifica di build una prova di funzionamento dell'accesso Google.
- Il salvataggio persistente dell'account e l'elenco degli stream restano un intervento applicativo separato. Non è sufficiente creare il client OAuth per implementare queste funzioni.
