# MultiLive — creazione evento YouTube

## Configurazione Google Cloud (necessaria prima del collaudo)
1. Nel progetto Google Cloud del titolare dell'app, abilita **YouTube Data API v3**.
2. Configura Google Auth Platform (branding, audience, data access). In modalità Testing aggiungi gli account autorizzati come test users; autorizza lo scope https://www.googleapis.com/auth/youtube.force-ssl. Il canale deve essere abilitato alle dirette. Per una distribuzione più ampia possono essere necessari verifica OAuth e pubblicazione del consenso.
3. Crea un client OAuth iOS per il bundle ID effettivo installato (base: it.courtside.camera.multilive; verificare eventuale modifica SideStore). In GitHub Settings > Secrets and variables > Actions > Variables crea BAT_YOUTUBE_IOS_CLIENT_ID con il client ID iOS (non un client secret). Il workflow imposta lo schema di callback inverso. Ricompila. Senza questa variabile la creazione iOS mostra un messaggio di configurazione mancante.
4. Crea un client OAuth Android per it.battv.app.multilive e SHA-1 del certificato dell'APK effettivo. Il job Android stampa l'impronta con apksigner. Le build debug dei runner possono avere certificati diversi: prima di distribuire stabilmente adottare una firma persistente, oppure registrare l'impronta della specifica build di test. Non inserire chiavi private nel repository. Google Play Services è necessario.

## Test su dispositivo
- Camera > Diretta > YouTube > Crea evento YouTube dall'app. Inserire titolo, descrizione, data/ora, visibilità (default non in elenco) e dichiarazione del pubblico.
- Autorizzare l'account Google che gestisce il canale. L'app chiama liveStreams.insert, liveBroadcasts.insert e liveBroadcasts.bind con avvio e stop automatici. Nessun avvio video fino al comando esplicito.
- Verificare che URL RTMPS e chiave siano compilati e che il link copiato corrisponda al nuovo evento. Avviare dalla Camera e poi testare anche dalla Regia. Fermare e verificare la conclusione su YouTube (circa un minuto).
- Verificare rifiuto del consenso, canale non abilitato, rete interrotta e fallback manuale. In caso di errore parziale controllare YouTube Studio prima di riprovare: non vengono ripetute automaticamente richieste di creazione, per evitare duplicati; possono rimanere risorse non associate.
- Controllare menu e Chiudi su telefono in landscape e tablet, e Facebook invariato.

I token OAuth sono usati solo in memoria per la richiesta; non vengono passati al WebView, salvati nel repository o inviati via Bluetooth. Le credenziali RTMPS seguono la gestione preesistente (Portachiavi iOS, memoria Android per la chiave). Il link dell'evento è mantenuto nella sessione dell'app: copiarlo prima di chiudere. Non è implementato un elenco di eventi preesistenti o la verifica dello stato pubblico. I test UI simulano il bridge, non effettuano richieste reali a Google.

Riferimenti: https://developers.google.com/youtube/data/live/guides/implementation/broadcasts-and-streams ; https://developer.android.com/identity/authorization ; https://developers.google.com/identity/protocols/oauth2/native-app
