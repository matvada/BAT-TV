# BAT TV — prova beta DJI Osmo Mobile 6

**Stato:** beta iOS 0.3.0 (build 20261206), con motori OM6 già azionati in una prova dell'utente, ma miglioramenti BLE/movimento NON ancora validati su OM6 fisico e NON idonei a una diretta ufficiale.
Branch: `beta/om6-autofollow`. La beta non va unita a `main` né pubblicata senza autorizzazione.

## Isolamento
- Bundle ID beta: `it.courtside.camera.om6beta`, diverso da BAT TV ufficiale.
- L'interfaccia OM6 beta è visibile **solo nel ruolo Camera**, con comando STOP sempre a disposizione.
- Nessuna modifica alla grafica trasmessa, allo stato partita, alla Regia Android o al collegamento BLE dei controller.
- L'IPA beta è un artifact non firmato della verifica PR. Nessuna GitHub Release e nessuna modifica a SideStore ufficiale.
- Le impostazioni e le credenziali della beta sono separate dall'app ufficiale.

## Funzionamento progettato
1. Il video passa dal mixer HaishinKit a un listener locale che usa Vision (`VNDetectHumanRectanglesRequest`) fino a circa 4 volte al secondo, saltando i frame quando un'analisi è già in corso.
2. Una stima grossolana del centro delle persone osservate genera solo un valore orizzontale; **non** rileva la palla e **non** comprende il gioco.
3. Il controller prova a trovare via CoreBluetooth un gimbal con nome OM6 o Osmo Mobile 6.
4. Su comando esplicito, segue la posizione stimata con un ciclo motorio di ~15 Hz indipendente dall'OCR/Vision; applica filtro del centro, zona morta, accelerazione limitata e velocità regolabile 0,75–2,00×. I pacchetti DUML da 21 byte vengono frammentati 20+1 senza intercalare comandi diversi; in coda resta solo il comando più recente.
5. Con soggetto assente, stop richiesto dall'utente, passaggio di ruolo, app in background o perdita BLE, arresta il movimento automatico.

## Limiti essenziali
- Il protocollo Bluetooth DJI Osmo Mobile 6 utilizzato non è documentato o garantito da DJI.
- La presenza di una connessione BLE **non prova** che il gimbal esegua comandi o che la direzione sia corretta.
- L'implementazione DUML va testata *prima* con movimenti manuali di 0,2 secondi, senza persone davanti al braccio rotante.
- Il rilevamento persone può sbagliare quando ci sono molti giocatori, distanze elevate, occlusioni e rotazione del telefono.
- La stima del centro persone **non è tracking dell'azione** e può essere inutile per un'intera partita.
- L'app iOS non è stata compilata da questo ambiente Linux e il supporto fisico OM6 non è stato collaudato.
- Una singola connessione Bluetooth con il gimbal non deve interferire con il BLE già usato per Camera/Regia/Punteggi: verificare su dispositivi veri.

## Procedura prova in sicurezza
1. Montare e bilanciare l'iPhone 15 Pro sull'OM6; lasciare area di rotazione libera.
2. Aprire la **beta**, selezionare Camera; non aprire DJI Mimo nello stesso momento.
3. Toccare `OM6 β`, poi `Cerca OM6`: la beta verifica **dispositivi BLE già collegati a iOS su FFF0**, recupera l'ultima periferica OM6 salvata e tenta subito il riaggancio. Se l'ultima periferica non risponde entro 8 secondi, elimina soltanto la propria cache BLE e passa alla scansione radio per 10 secondi, **senza eliminare l'abbinamento di sistema**. In presenza di più candidati, selezionare OM6. Se non appare, riportare `Dispositivi BLE visti`, `Nomi rilevati` e il nome in Impostazioni iOS. Un dispositivo connesso tramite Bluetooth classico o già occupato da DJI Mimo potrebbe non essere accessibile tramite CoreBluetooth: il sistema non permette a un'app di forzare l'unpairing.
4. **Senza streaming**, toccare `◀ prova` e `prova ▶` una sola volta ciascuno: ora sono impulsi di circa 0,55 secondi a velocità intermedia, non singoli scatti. Usare STOP se il movimento è inatteso. Non tenere l'OM6 vicino a oggetti o persone.
5. Se collegamento e movimenti sono verificati, attivare `Segui gruppo giocatori` davanti a una o due persone in palestra. Iniziare con velocità **0,75×** e aumentare gradualmente a 1,25× e 1,5× solo se il movimento è fluido. Verificare che l'inquadratura insegua il gruppo nella direzione corretta; usare `Inverti rotazione` se necessario. Controllare se l'aumento di velocità introduce oscillazioni o vibrazioni.
6. Verificare che senza persone il gimbal smetta di muoversi; ripetere con permesso fotocamera negato, Bluetooth disconnesso e app in background. Confermare che lo STOP invii l'arresto e che il gimbal non continui a ruotare dopo la perdita dell'app o della camera.
7. Infine, solo in test privato, provare overlay + RTMPS e verificare qualità/latency/temperatura per 10–15 minuti, poi scenario con tre controller BLE.
8. Non usare durante partite ufficiali finché non sono stabili e ripetibili gli esiti e non è prevista una modalità manuale di sicurezza.

## Criteri per dire “beta fisicamente funzionante”
- iPhone trova e collega OM6; STOP arresta il moto.
- Prove sinistra/destra eseguono spostamento breve nella direzione voluta.
- Con una persona inquadrata la videocamera mantiene il soggetto approssimativamente centrato in movimento lento.
- In assenza di soggetto e dopo uscita dalla schermata, nessuna rotazione persistente.
- La diretta privata mantiene audio, overlay e stabilità; il Bluetooth di Regia/Punteggi resta utilizzabile.

Fonti tecniche di riferimento (non garanzia di compatibilità):
- https://github.com/sameeeeeeep/dji-gimbal-mac-control — esempio indipendente macOS che descrive Bluetooth DJI OM6.
- https://docs.haishinkit.com/swift/2.0.0/Protocols/MediaMixerOutput.html

## Verifica specifica problemi riscontrati il 6 dicembre 2026
- **Bluetooth già abbinato:** non cancellare l'OM6 dalle impostazioni. Connettere una volta tramite BAT TV e chiudere/riaprire la beta; controllare recupero automatico e riconnessione su dispositivo già associato. Ripetere dopo avere aperto e poi chiuso DJI Mimo.
- **Fluidità:** con una persona che attraversa l'immagine lentamente, confrontare 0,75× / 1,25× / 1,75× e verificare che la rotazione sia continua. In caso di oscillazione o movimenti bruschi tornare a 0,75× e STOP.
- Non attribuire ai soli test CI alcuna validazione dei motori reali o del comportamento della connessione iOS su un gimbal accoppiato.
