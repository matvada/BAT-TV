# Regola obbligatoria di interfaccia — BAT TV

Decisione progettuale del 6 dicembre 2026, a seguito del problema reale del pannello OM6 Beta 0.4.0: la lista di dispositivi e le informazioni Bluetooth si espandevano oltre i confini dello schermo, impedendo di chiudere il pannello.

## Invariante: nessun elemento interattivo fuori dal viewport

1. **Tutti i controlli interattivi devono rimanere entro il viewport visibile e la safe area** in entrambe le orientazioni, su iPhone piccoli e grandi e in ogni layout tablet.
2. Ogni pannello con liste o testo di lunghezza variabile deve avere dimensioni massime derivate dalla dimensione effettiva del viewport e **contenuto interno scorrevole**. Non lasciare che un `VStack` con dati BLE/OCR si espanda senza limiti.
3. **Chiudi, Indietro, Annulla e STOP/emergenza** non devono essere dentro la sezione scorrevole o occultabili da pannelli che aumentano di altezza. Devono restare accessibili e cliccabili in qualunque stato, anche mentre arrivano notifiche Bluetooth.
4. Le stringhe di stato e i nomi dei dispositivi sono dati esterni: possono essere lunghi, multipli o imprevisti. Gestirli con wrapping e clipping dentro un contenitore limitato.
5. Le finestre modali e gli overlay devono rispettare l'area sicura, non intercettare accidentalmente il tocco su pulsanti di chiusura o sull'interfaccia Camera.
6. Il rendering corretto della grafica **trasmessa** non dimostra che l'interfaccia **SwiftUI locale** sia corretta. Richiede test specifici.
7. Ogni cambiamento di layout deve essere testato **prima** della compilazione e del rilascio del pacchetto beta: viewport compatti, portrait/landscape, elenco BLE vuoto, una voce, molte voci, nomi lunghi, testi di errore estesi e Dynamic Type.

## Controlli automatici nel branch OM6

- `tests/check-om6-viewport.py`: controlla che la struttura SwiftUI vincoli il pannello alla viewport e lasci l'header STOP/Chiudi fuori dal corpo scorrevole.
- `tests/OM6ViewportRegression.swift` + `iPhone/COURTSIDE/OsmoViewportLayout.swift`: verifica geometrie del pannello in più dimensioni, con pannello aperto/chiuso.
- `.github/workflows/verify-branch.yml`: esegue questi controlli **prima** di scaricare il modello AI e prima di `xcodebuild`.

## Validazione manuale obbligatoria

Su un dispositivo reale, aprire **Camera → OM6 β**, eseguire `Cerca OM6` con dispositivo già associato e con più periferiche visibili, aprire e chiudere il pannello ripetutamente, ruotare il telefono, cambiare modalità, scollegare/ricevere errore BLE. Verificare che **Chiudi e STOP restino sempre visibili**; nessun elemento esca dal viewport o copra permanentemente l'interfaccia. Aggiungere prove su schermate reali e screenshot per regressioni future. Il test statico/geometrico da solo non sostituisce questa verifica visiva.
