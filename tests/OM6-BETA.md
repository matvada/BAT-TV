# BAT TV — prova beta DJI Osmo Mobile 6

**Stato:** prototipo sperimentale iOS, NON convalidato sul dispositivo OM6 e NON idoneo a una diretta ufficiale.
Branch: `beta/om6-autofollow`. La beta non va unita a `main` né pubblicata senza autorizzazione.

## Isolamento
- Bundle ID beta: `it.courtside.camera.om6beta`, diverso da BAT TV ufficiale.
- L'interfaccia OM6 beta è visibile **solo nel ruolo Camera**, con comando STOP sempre a disposizione.
- Nessuna modifica alla grafica trasmessa, allo stato partita, alla Regia Android o al collegamento BLE dei controller.
- L'IPA beta è un artifact non firmato della verifica PR. Nessuna GitHub Release e nessuna modifica a SideStore ufficiale.
- Le impostazioni e le credenziali della beta sono separate dall'app ufficiale.

## Funzionamento progettato
1. Il video passa dal mixer HaishinKit a un listener locale che usa Vision (`VNDetectHumanRectanglesRequest`) massimo circa 3 volte al secondo.
2. Una stima grossolana del centro delle persone osservate genera solo un valore orizzontale; **non** rileva la palla e **non** comprende il gioco.
3. Il controller prova a trovare via CoreBluetooth un gimbal con nome OM6 o Osmo Mobile 6.
4. Su comando esplicito, prova a spedire impulsi BLE DUML con il comando di velocità *yaw* verso il gimbal, con valori limitati e temporizzazione prudente.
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
3. Toccare `OM6 β`, poi `Cerca OM6`: la beta cerca prima i dispositivi **già collegati ad iOS tramite BLE/FFF0** e poi esegue una scansione degli annunci Bluetooth. Se compare un candidato OM6, premere **Collega OM6...**. In caso contrario annotare `Dispositivi BLE visti`, `Nomi rilevati` e il nome visualizzato dall'iPhone. La connessione nelle Impostazioni Bluetooth non garantisce una connessione GATT accessibile tramite CoreBluetooth; chiudere DJI Mimo e spegnere/riaccendere OM6 prima di riprovare, senza cancellare immediatamente gli abbinamenti.
4. **Senza streaming**, toccare `◀ prova` e `prova ▶` una sola volta ciascuno, verificando la direzione. Usare STOP se il movimento è inatteso.
5. Se collegamento e movimenti sono verificati, attivare `Segui gruppo giocatori` davanti a una o due persone in palestra. Verificare che muovendo il gruppo l'inquadratura si sposti verso il centro, non nel verso opposto. Usare `Inverti rotazione` se necessario.
6. Verificare che senza persone il gimbal smetta di muoversi; ripetere con permesso fotocamera negato, Bluetooth disconnesso e app in background.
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
