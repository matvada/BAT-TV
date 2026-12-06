# BAT TV OM6 — Beta 0.4.0: selezione oggetto e pallone AI

Stato: **prototipo sperimentale, NON collaudato sul campo**.
Branch `beta/om6-autofollow`, PR #15. Non pubblicare né unire su `main`.

## Funzionalità

- Ruolo Camera, pannello `OM6 β`, menu `Soggetto`:
  - **Giocatori:** il precedente centro delle persone.
  - **Area selezionata:** premi `Disegna rettangolo sull'anteprima`, trascina un riquadro intorno all'oggetto (palla visibile, maglia, giocatore) e l'app prova a seguirlo tramite `VNTrackObjectRequest`.
  - **Pallone AI:** `YOLOv3TinyInt8LUT.mlmodel`, rete neurale COCO localmente incorporata nella IPA; usa soltanto la classe `sports ball`, con riconoscimento periodico e tracking Vision tra due riconoscimenti.
- Contorno giallo del bersaglio sullo schermo Camera, non inserito nel mixer di streaming.
- Ciclo motori BLE OM6 ~15Hz, filtro e accelerazione regolabili, STOP, autosospensione senza soggetto.
- Il video non viene inviato ai server per il riconoscimento; ogni frame viene analizzato sul dispositivo.
- La Regia, il lettore punteggi, le chiavi RTMPS e la grafica ufficiale restano separati.

## Modello effettivamente impiegato

`YOLOv3TinyInt8LUT.mlmodel` è fornito dalla **galleria Core ML di Apple**:
https://developer.apple.com/machine-learning/models/

Download modello: 
https://ml-assets.apple.com/coreml/models/Image/ObjectDetection/YOLOv3Tiny/YOLOv3TinyInt8LUT.mlmodel

Modello YOLOv3 Tiny (~9 MB di pesi quantizzati), destinato al riconoscimento degli **80 oggetti COCO**, compresa la classe inglese `sports ball`. **Non è un modello addestrato appositamente su palloni da basket o riprese di questo campo**, quindi affidabilità su una partita, palloni piccoli, occlusioni e riconoscimento della palla durante passaggi non sono garantiti. La licenza modello è indicata come MIT nel repository di modelli YOLOv3 di Apple: https://huggingface.co/apple/coreml-YOLOv3. Verificare termini e attribuzioni del modello esatto prima della distribuzione pubblica.

Il file binario non è nel repository: in `scripts/fetch-ball-model.sh` viene scaricato durante la compilazione dal sito Apple e Xcode lo compila e lo incorpora nella IPA. La diretta NON richiede Internet per eseguire il detector.

## Prove obbligatorie su iPhone e OM6

1. Installare la beta 0.4.0 sulla beta esistente (stesso bundle ID), non sull'app ufficiale.
2. Abilitare Bluetooth, montare e bilanciare iPhone, verificare che la Camera parta e che l'OM6 si ricolleghi senza eliminare l'abbinamento da iOS.
3. Senza diretta, controllare sinistra/destra e STOP.
4. `Area selezionata`: selezionare un oggetto immobile grande e poi spostarlo lentamente; il riquadro giallo deve seguire l'oggetto e il gimbal deve riportarlo al centro. Se il tracking lo perde, l'OM6 deve fermarsi.
5. `Pallone AI`: presentare un pallone ben illuminato a distanza ravvicinata, verificare `Pallone rilevato · AI` e spostarlo lentamente. Provare poi in palestra senza folla e durante passaggi, annotando i falsi positivi e il ritardo. In caso di assenza bersaglio, non deve continuare a ruotare.
6. Verificare che il contorno non appaia nel video RTMPS e che l'audio, lo scoreboard e il BLE Regia/Punteggi rimangano integri.
7. Test a distanza/campo reale e sotto carico (temperatura, FPS, latenza), sempre con operatore pronto allo STOP. **Non usarla su una diretta ufficiale senza superare questi test**.

## Limitazioni note

- Vision richiede un riquadro iniziale per l'oggetto selezionato. Il tracker può seguire un giocatore o un elemento dello sfondo invece del pallone se diventa invisibile.
- Il detector COCO non determina il possesso, la direzione di gioco, né la squadra.
- Il pallone, soprattutto a distanza, può essere più piccolo del dettaglio utile alla rete quantizzata.
- Le coordinate dell'overlay e il verso di rotazione sono da verificare su iPhone landscape; si può invertire la rotazione con `Inverti rotazione`.
- Il protocollo OM6/DUML via BLE non è un'integrazione ufficiale DJI e non ha garanzie di compatibilità firmware.
