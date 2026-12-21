# scanIT — fotogrametría iPhone → Mac

Dos apps nativas Swift que se comunican solo a través de una **carpeta de sesión con `session.json`**:

- **CaptureApp** (iPhone, iOS 26): **grabación guiada con ARKit** — apuntas a la pieza (Vision la contornea en vivo), tocas *Empezar* y, mientras la rodeas, la app dispara sola en cada punto de una cúpula dibujada en realidad aumentada alrededor de la pieza, guardando la pose de ARKit de cada foto (escala en cualquier iPhone y volumen de la pieza). *Cancelar* y *Terminar* explícitos. Modo manual (Ajustes) para piezas difíciles: captura determinista con la gran angular física (foco, exposición y balance de blancos bloqueados, flash apagado), HEIF 48 MP o Bayer RAW 12 MP, HUD de anillos, disparo automático, QA de nitidez en vivo con MPS, máscaras de Vision y envío por Wi‑Fi (Bonjour + SHA‑256).
  **Modo combinado con LiDAR** en iPhone/iPad Pro: cada toma (o una de cada N, si la salida no admite profundidad a 48 MP) guarda también su profundidad LiDAR y los intrínsecos de la cámara.
- **ReconStudio** (macOS 26): **proceso automático hasta el STL**, rediseño Liquid Glass con capas en el visor, recepción Wi‑Fi, QA y poda en GPU (MPS), reconstrucción con `PhotogrammetrySession` con todos sus parámetros, monitor de `.automaticDownsampling`, **escala métrica automática con la hoja de calibración o con LiDAR**, verificación con calibre (2 puntos) y STL en milímetros apoyado como estaba la pieza.
- **Enlace en vivo** entre los dos: mientras capturas, el Mac ve la cámara del iPhone, recibe cada foto al momento y reconstruye
  una vista previa 3D cada pocas tomas; el iPhone recibe de vuelta la cobertura y qué zonas faltan.
- **`scanit`** (CLI): lo mismo sin interfaz, para benchmarks y para trabajar sin Xcode.

**Cómo se usa:** [docs/GUIA.md](docs/GUIA.md), paso a paso para el iPhone y el Mac. Es la misma guía que muestran las
apps (se abre sola la primera vez; después, botón «?» en el iPhone y Ayuda › Guía de ReconStudio, ⌘?, en el Mac).
Los textos viven en `ScanCore/Guide/Guide.swift`; tras cambiarlos, `scanit guide --out docs/GUIA.md` regenera la copia.

## Estructura

```
Packages/ScanCore    contrato de sesión, SHA-256, grafo MPS, máscaras Vision, profundidad, OBJ/STL, BVH,
                     estimador de escala LiDAR, protocolo Wi-Fi (iOS + macOS)
Packages/ReconKit    ReconEngine (PhotogrammetrySession, poda, fusión LiDAR, STL), ReconStudioUI, scanit
Apps/CaptureApp      app de iPhone (SwiftUI + AVFoundation)
Apps/ReconStudio     punto de entrada de la app de Mac
scanIT.xcodeproj     proyecto de Xcode (dos apps; las carpetas de Apps/ se sincronizan solas con el disco)
```

Carpeta de sesión: `session.json`, `frames/0001.heic|dng`, `masks/0001_mask.tif`, `depth/0001_depth.tif`,
`meta/0001.json`, `exports/` (`model.usdz`, `obj/`, `poses.json`, `sparse_cloud.ply`, `part_scaled_mm.stl`, `bench.json`).

Escala, en todo el proyecto: `mm = coordenada del modelo (m) × 1000 × factor`. Prioridad por defecto:
hoja de calibración → LiDAR → calibre de 2 puntos; las demás fuentes quedan como verificación cruzada.

## Hoja de calibración (cualquier iPhone, también sin LiDAR)

Hay un **asistente** en las dos apps: en el iPhone, *Ajustes › Hoja de calibración* (o tocando el aviso «Hoja detectada
sin medir» al apuntar); en el Mac, *Archivo › Hoja de calibración…* (⇧⌘K). Imprimir, medir y guardar, una vez por hoja.

1. Imprime el PDF **al 100 %** (desde el asistente, o `scanit sheet hoja.pdf --paper a4|letter`).
2. Mide con el calibre la distancia entre las cruces A–B y C–D (nominal 140 mm). Las impresoras se desvían 0,5–1,5 %
   y a veces distinto en cada eje; la app lo corrige con estas dos medidas. El asistente las comprueba al vuelo
   (exacta < 0,5 %, normal ≤ 2 %, más de un 2 % suele ser «ajustar a la página», y avisa si parecen centímetros).
3. Apoya la pieza en el recuadro y apunta: el iPhone reconoce la hoja (basta un código) y lo confirma antes de empezar;
   las medidas del iPhone viajan con cada escaneo y el Mac las adopta si aún no tiene las suyas. Para la pasada
   volteada, retira la hoja (el iPhone lo recuerda si la sigue viendo).
4. Tras reconstruir, ReconStudio/`scanit` detecta los 8 códigos QR con Vision, los triangula con las poses de RealityKit,
   estima la focal con un ajuste conjunto (Levenberg–Marquardt) que trata la hoja como cuerpo rígido y obtiene escala,
   residuo de la hoja en mm, deformación H/V y el plano de la hoja: el STL sale apoyado en la cama como en la captura.
5. **Precisión lograda**: Inspector › Escala muestra la precisión estimada sobre el lado mayor de la pieza
   («±0,2 % · ±0,27 mm en 109 mm»; hoja medida ±0,2 %, sin medir ±1,2 %, LiDAR ±0,5 %, ARKit ±1,5 %, calibre ±0,5 mm
   sobre lo medido) y avisa si otra fuente se aparta más de lo que explican las dos. También va en el aviso «STL listo»
   y en el iPhone. Si mediste la hoja después de procesar, «Recalcular la escala con la hoja medida» la mejora.

## Grabación guiada (iPhone)

1. **Apunta** a la pieza: Vision la detecta y la contornea en azul (si hay varios objetos, toca el que quieres).
2. **Empezar**: ARKit fija la pieza en el espacio con los puntos que caen dentro del contorno y el plano de la mesa
   (centro, radio, altura); se bloquean foco, exposición y balance de blancos.
3. **Rodéala**: alrededor aparece una cúpula de 60 puntos (24 a 10°, 24 a 35°, 12 a 62°). La foto se hace sola cuando la
   cámara está sobre un punto pendiente, la pieza en el centro, a la distancia de la primera foto y el teléfono quieto
   0,25 s (vibra y el punto se pone verde). Arriba, una indicación («Rodea hacia la derecha», «Sube…», «Más despacio»);
   abajo, el mapa de la cúpula visto desde arriba y el progreso por anillo. El centro se afina con el cruce de los ejes
   ópticos de las fotos ya hechas. Capas (contorno, cúpula, mapa) activables.
4. **Voltear** (opcional): segunda pasada con la pieza boca abajo (28 puntos), en un mundo de ARKit nuevo.
5. **Terminar** marca la captura como completa (`captureFinishedAt`) y el Mac la procesa sola; **✕** la descarta: borra las
   fotos del iPhone y el Mac manda su copia a la Papelera (antes se corta la subida para que nada la recree).

Las fotos son las de alta resolución de ARKit (`captureHighResolutionFrame`, ~12 MP según el iPhone) con su pose
(`ShotRecord.arkit`) e intrínsecos; la lógica (cúpula, disparo, localización) está en `ScanCore/Capture/CaptureDome.swift`
con tests. En el simulador, la escena sintética hace de cámara y un «usuario virtual» sigue las indicaciones (o te mueves
arrastrando): completa la cúpula en ~1 minuto. Allí las poses llevan un 1,2 % de error de escala a propósito, como una IMU real.

## Enlace en vivo iPhone ↔ Mac

1. En ReconStudio, el receptor Wi‑Fi muestra un código de 6 dígitos.
2. En el iPhone, botón del Mac (arriba a la izquierda) → escribe el código → elige tu Mac. Queda recordado: la próxima vez
   se enlaza solo, y sin código, en cuanto ambos están en la misma red.
3. Captura como siempre. Mientras tanto:
   - **El Mac ve la cámara** (~8 fotogramas/s a 640 px), los anillos cubiertos y el último mensaje del iPhone.
   - **Cada foto sube al guardarse** (con su profundidad y su máscara), verificada por SHA‑256. Al terminar de fotografiar,
     la sesión ya está completa en el Mac. Si la Wi‑Fi se corta, al volver solo sube lo que falte. Las subidas van en
     cola, de una en una: una foto nueva no corta la que está subiendo, y un escaneo terminado sigue subiéndose aunque
     empieces otro, el Mac no esté a la vista o cierres la app (la cola se recuerda hasta que el Mac lo confirma).
   - **Vista previa 3D**: con 12 fotos, y después cada ~8 fotos nuevas, el Mac reconstruye un modelo rápido (detalle
     `preview`, fotos a 1600 px: 3–10 s), calcula qué partes han visto menos de 3 cámaras y lo convierte en avisos:
     «Zona poco vista: lado −X (40 cm²)», «Falta la parte de arriba: haz el anillo Superior», «3 fotos sin alinear».
   - **El iPhone recibe** el recuento de fotos ya en el Mac, el porcentaje de cobertura, el tamaño aproximado de la pieza
     (si hay LiDAR u hoja) y el mapa de cobertura (verde / naranja / rojo) para ver el hueco con la pieza aún en la mesa.

4. **Fotos que faltan.** El Mac puede pedir fotos de un escaneo ya hecho (desde Diagnóstico, o la IA con `request_photos`). Llegan
   al iPhone por el canal en vivo con una imagen por vista, se hacen como un escaneo corto (`session.json`: `complements`) y el
   Mac las suma al original y lo vuelve a procesar. La petición vive en `exports/photo_request.json`.

El iPhone y el Mac se mandan una señal cada 2 s: un corte se nota en unos 8 s (TCP solo tardaba unos 25) y el iPhone vuelve a
enlazarse casi al momento. Las novedades se negocian al saludar (`features`): una versión anterior sigue funcionando sin ellas.

Todo queda en `exports/live/` de la sesión: no toca el modelo final ni las escalas. Lo que el Mac haya editado en una sesión
(fotos excluidas, calibración, cotas) se conserva cuando el iPhone vuelve a enviarla o sigue sincronizando.

Sin iPhone se puede probar igual: la app en el **simulador de iOS** usa una cámara simulada (una pieza sintética sobre la
hoja de calibración, con "LiDAR" exacto) y recorre los anillos sola con el disparo automático; y por terminal,
`scanit serve <carpeta>` hace de Mac y `scanit live-send <sesión> --code … --port …` hace de iPhone.

### Seguridad del enlace

Todo el enlace (vista previa, fotos, avisos) va **cifrado** con TLS 1.2 y una clave precompartida (suite
`TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`):

- **La primera vez**, la que los dos derivan del código (HKDF‑SHA256). El código no viaja nunca: si no coincide, el handshake
  falla y el iPhone dice «Código de emparejamiento incorrecto» (y no reintenta solo con ese código). Tras 5 códigos erróneos en un
  minuto el Mac corta toda conexión durante 30 s antes del handshake, incluso con el código bueno, para no confirmar un acierto.
- **A partir de ahí**, una clave propia de ese iPhone: 32 bytes al azar que el Mac le da en esa primera conexión, ya cifrada. Cada uno
  la guarda en su Llavero (`LinkKey`, `LinkKeyring`; hasta 12 iPhones). El código deja de usarse.

El receptor solo acepta equipos de la red local. «Generar código nuevo» en ReconStudio olvida todos los iPhones: tendrán que teclear el
nuevo. No hay reanudación de sesiones TLS, para que eso valga al momento.

**El límite real:** 6 dígitos son un millón de combinaciones. Quien solo escucha la Wi‑Fi no puede probarlas (la parte ECDHE lo
impide), pero alguien en tu red que se haga pasar por tu Mac **justo mientras emparejas** podría adivinar el código con ese intento. Después ya
no: sin la clave no hay nada que adivinar, y si el iPhone ve que «tu Mac» no la reconoce, no prueba el código por su cuenta; te pide que
lo teclees. En una red que no controlas, empareja en casa.

## Proceso automático en el Mac (de las fotos al STL)

Cuando el iPhone pulsa **Terminar**, ReconStudio procesa la captura sola y avisa con «STL listo» (aviso del sistema y en el
iPhone, si sigue enlazado); el botón **Procesar** lo repite para cualquier escaneo (también importado) y `scanit auto` hace
lo mismo en la terminal. Pasos, con su informe en `exports/auto.json`:

1. **Fotos**: nitidez y exposición en GPU y poda prudente (si quisiera descartar más de un 30 %, se usan todas y avisa).
2. **Reconstrucción**: `full` a resolución completa con fotos de hasta ~25 MP (las de la captura guiada); con 48 MP, los
   ajustes por memoria del Mac. Siempre con las **máscaras de Vision** del iPhone si las hay: aíslan la pieza del fondo.
3. **Escala**: hoja de calibración si aparece en las fotos, LiDAR si hay profundidad y **ARKit** si la captura fue guiada.
   La de ARKit compara las posiciones del iPhone medidas por ARKit (metros reales) con las de la reconstrucción: mediana
   de los cocientes de distancias entre cámaras, tomas que no encajan fuera, y alineación por pasada (Horn). Funciona en
   cualquier iPhone, sin LiDAR ni hoja; precisión típica ±1–2 % (la de la IMU), así que la hoja sigue siendo la referencia
   fina (±0,2 %). Todas las fuentes disponibles se comparan entre sí.
4. **Aislar la pieza**: con el centro, radio, altura y mesa que midió el iPhone y la alineación ARKit ↔ modelo, se
   construye el volumen de la pieza (`exports/crop.json`): fuera la mesa (corte exacto por su plano), el suelo, objetos
   vecinos y restos sueltos, y la base se cierra con una tapa plana; con pasada volteada se conserva la cara que tocaba la
   mesa. El STL sale además orientado con la vertical real (apoyado como estaba). Se puede desactivar en *Exportar*.
5. **Diagnóstico** (sin LLM) y **STL** en milímetros.

En el visor 3D, las **capas** se encienden desde el panel flotante: textura, forma (sombreado), cobertura por cámaras,
pieza aislada (tal como sale en el STL), cámaras de la reconstrucción, trayectoria de ARKit (si coincide con las cámaras,
la escala es fiable), volumen de recorte y cúpula de la captura guiada (puntos hechos y pendientes). En *Fotos*, el
interruptor *Máscaras* resalta lo que Vision considera la pieza en cada foto.

## Diagnóstico

`scanit diagnose` o pestaña *Diagnóstico*: huecos y piezas sueltas de la malla, caras planas y cilindros detectados
(agujeros/resaltes con Ø), cobertura de cámaras (zonas poco vistas, p. ej. la base sin pasada volteada), comprobación de **cotas
conocidas** (diámetro, espesor, distancia, longitud total) y una lista de problemas por reglas con su recomendación. Todo en mm y
en el mismo sistema que el STL. Vistas renderizadas en `exports/diagnostics/`.

## IA por MCP

La app no lleva IA dentro ni guarda claves: es un **servidor MCP**, y cualquier programa que hable MCP (Claude, Codex, Gemini…) mira,
mide, corrige y rehace las piezas con la cuenta del usuario. *Inspector › IA › Conectar una IA…* da la línea para cada programa:

```bash
claude mcp add --scope user scanit -- "/Applications/ReconStudio.app/Contents/MacOS/ReconStudio" mcp
codex mcp add scanit -- "/Applications/ReconStudio.app/Contents/MacOS/ReconStudio" mcp
gemini mcp add --scope user scanit "/Applications/ReconStudio.app/Contents/MacOS/ReconStudio" mcp
```

- **Formas exactas**: el LLM describe la pieza con prismas, cilindros, conos, revolución, grabados y texto, con medidas con nombre
  (`modeling_guide`, `build_model`, `edit_model`), y `fit_model` ajusta esas medidas, las cámaras y la óptica al contorno real de la pieza
  en todas las fotos. `apply_model` la pone en lugar de la malla escaneada, que no se toca.
- **Medir en las fotos**: `face_photo` (una cara de frente, con regla en mm y mapa de relieve), `zoom_photo`, `locate_points`, `section_part`.
- **Comprobar**: `compare_with_photos`, `compare_with_depth`, `inspect_topology`, `find_defects`, `view_part`.
- **Retocar la malla**: `clean_remnants`, `edit_mesh`, `perfect_shape`, `apply_print_fix`. **Escala**: `set_scale`. **Traer una malla hecha
  fuera** (OpenSCAD, Blender…): `import_model`. **Entregar**: `export_part`, `report_findings`.
- En la app, panel *IA*: lo que hace en vivo (con el borrador en el visor), qué revisar, las medidas para corregirlas con un número y
  una línea de tiempo con cada cambio y cada borrador, para recorrer en el visor cómo evoluciona la pieza y volver a cualquier punto.

## Sin Xcode (solo Command Line Tools)

```bash
./scripts/test.sh                                   # tests de ScanCore y ReconKit
cd Packages/ReconKit && swift build -c release
.build/release/scanit info                          # disponibilidad y límites de PhotogrammetrySession en este Mac
.build/release/scanit import ~/Fotos/pieza ~/Sesiones/pieza    # fotos sueltas (AirDrop/app Cámara) → sesión
.build/release/scanit qa ~/Sesiones/pieza --prune
.build/release/scanit auto ~/Sesiones/pieza         # todo: poda, reconstrucción, escala, recorte, diagnóstico y STL
.build/release/scanit recon ~/Sesiones/pieza        # ajustes por defecto según la memoria del Mac
.build/release/scanit scale ~/Sesiones/pieza        # escala por LiDAR y/o la trayectoria de ARKit
.build/release/scanit markers ~/Sesiones/pieza --sheet-h 139.6 --sheet-v 140.2   # escala por la hoja
.build/release/scanit calibrate ~/Sesiones/pieza --a x,y,z --b x,y,z --mm 50.0
.build/release/scanit stl ~/Sesiones/pieza
.build/release/scanit dims ~/Sesiones/pieza add --name "Alto" --kind overall --nominal 42.0 --axis z
.build/release/scanit diagnose ~/Sesiones/pieza
.build/release/scanit mcp ~/Sesiones               # el servidor MCP, sin la app
.build/release/scanit preview ~/Sesiones/pieza      # vista previa 3D rápida + cobertura (lo que hace el enlace en vivo)
.build/release/scanit serve ~/Sesiones --code 123456                     # receptor sin interfaz, con vista previa en vivo
swift run -c release reconstudio                    # la app de Mac, sin empaquetar
```

Usa siempre `-c release` para trabajar de verdad: en depuración el análisis de mallas grandes es unas 20 veces más lento
(un diagnóstico de 1 M de triángulos pasa de ~5 s a más de un minuto).

`scanit synth <carpeta> [--part rock|bracket] [--sheet --print-scale 0.985,0.992] [--no-depth] [--arkit [--arkit-scale-error 0.015]]`
genera una sesión sintética (render SceneKit, profundidad exacta, hoja mal impresa a propósito y, con `--arkit`, poses tipo
ARKit con rumbo y origen arbitrarios, el error de escala de la IMU que se indique y 1,5 mm de ruido) con verdad de terreno en
`truth/`. La pieza por defecto es la piedra; `--part bracket` es una escuadra mecánica (placa 70 × 45 × 12 mm con un agujero
pasante de Ø10 y un saliente de Ø16 × 14 mm) para validar caras planas, diámetros y alturas: `truth/truth.json` añade sus
medidas nominales en el sistema de `truth_mm.stl`.

## Con Xcode 26+

Requisitos: iOS 26 / macOS 26 (Liquid Glass y la foto de alta resolución de ARKit con ajustes propios).

```bash
open scanIT.xcodeproj
```

Esquemas `CaptureApp` (iPhone o simulador) y `ReconStudio` (Mac). Para el iPhone, pon tu equipo en *Signing & Capabilities*
(sirve el equipo personal gratuito) y activa el Modo de desarrollador en el teléfono. Para ReconStudio usa la configuración
Release (*Product › Scheme › Edit Scheme › Run › Build Configuration*).

Flujo: ReconStudio muestra un código de 6 dígitos → en el iPhone, botón del Mac, escribe el código y elige el Mac → captura
(el Mac va recibiendo y avisando) → QA y poda → Reconstruir → pestaña *Modelo, escala y STL*. Una sesión guardada también
se puede enviar entera después desde *Sesiones*.

## Validación hecha (sesión sintética, M4 Pro 24 GB)

Pieza de 143,5 × 110,0 × 124,1 mm, 72 vistas 1600×1200, detalle `reduced`:

| | Tiempo | Memoria pico | Tamaño de la malla |
|---|---|---|---|
| Con profundidad LiDAR | 57 s | 1,3 GB | +1,5 % sin escalar; **+0,9 % tras la escala LiDAR** (×0,9938, residuo RMS 0,26 mm) |
| Sin profundidad | 106 s | 1,1 GB | escala arbitraria (≈4,9× el tamaño real): necesita hoja o calibre |

Hoja de calibración, **sin LiDAR** (caso iPhone 15 Plus): pieza de 107,6 × 93,1 × 82,5 mm sobre una hoja impresa al
98,5 % × 99,2 %, 80 vistas 1600×1200, sin intrínsecos (focal estimada):

| | Resultado |
|---|---|
| Detección | 8 marcadores, 419 avistamientos en 80/80 fotos |
| Hoja sin medir | escala con el error de la impresora; deformación H/V detectada: −0,71 % (simulada −0,71 %) |
| Hoja medida | residuo 0,13 mm RMS (máx. 0,19 mm), deformación −0,01 %, focal 0,902 (real 0,905) |
| Escala vs. verdad | −0,28 % con focal estimada · +0,12 % con focal conocida |
| Superficie (`full`) | +0,3 / +0,4 mm en la zona bien vista; ≈ +1 mm en la mitad inferior (vista rasante) y base sin capturar (no hubo pasada volteada) |

Lo que queda era geometría de la malla de RealityKit, no calibración: el inflado venía de su recorte automático.
Sin él y con la malla acotada a la pieza (capturas guiadas, desde dic. 2026), la superficie queda a **−0,02 mm** de la
verdad (P10 −0,08 · P90 +0,03) en la piedra y la escuadra sintéticas, con agujero Ø10 → 9,98 y resalte Ø16 → 16,01.

Enlace en vivo (dic. 2026, simulador de iOS ↔ este Mac): 37 fotos con profundidad capturadas con el disparo automático,
todas recibidas y verificadas; vistas previas 3D en 3–7 s con 12–28 fotos; la cobertura subió de 61 % a 76 % al añadir el
anillo de 45°; el aviso «lado −X» y el mapa de cobertura llegaron al iPhone. Con el iPhone virtual (`scanit live-send`,
72 fotos con LiDAR contra la app ReconStudio): cuatro vistas previas y cobertura final del 98 %.

Enlace cifrado (dic. 2026): tests en loopback que pasan por un relé que copia el tráfico (ni el nombre de la sesión, ni
las rutas, ni los bytes de las fotos aparecen en claro), código erróneo por IP y por Bonjour (falla en < 1 s y cuenta una
vez), pausa tras 5 fallos y código regenerado en el mismo puerto. `scanit serve` + `scanit live-send` y el simulador de
iOS por Bonjour: código erróneo rechazado sin reintentos, el bueno reconecta solo y las fotos llegan con SHA‑256 OK.
Coste: el handshake añade ~1 ms; una conexión cifrada mueve ~400 MB/s en loopback (sin cifrar, 4–7 GB/s), muy por encima
de lo que da una Wi‑Fi, y el envío usa 3 conexiones en paralelo.

Proceso automático con captura guiada simulada (dic. 2026, `scanit synth --arkit --arkit-scale-error 0.015` + `scanit auto`,
build de depuración): 60 fotos → STL en 42 s (reconstrucción `full` 27 s, diagnóstico 14 s). La escala ARKit recupera la de la
trayectoria con ~0,1 % de error (difiere un 1,41 % del LiDAR exacto, justo el 1,5 % de error de IMU simulado). Pieza sobre la
hoja reconstruida *sin* recorte de RealityKit (la hoja A4 entra en la malla): el volumen guiado la quita y cierra la base, STL
107,6 × 95,3 × 81,6 mm frente a 107,6 × 93,1 × 82,5 mm de verdad.

## Pendiente de verificar

- **Grabación guiada en un iPhone real**: probada en el simulador (escena sintética, usuario virtual); en dispositivo queda
  por ver la resolución real de las fotos de ARKit, el contorno de Vision en vivo con piezas reales, el ritmo del disparo
  con el teléfono en mano, la precisión real de la escala ARKit (±1–2 % esperado) y el consumo. La app es solo para iPhone:
  en iPad, iOS 26 ya no permite forzar pantalla completa en vertical y la vista guiada asume el teléfono en vertical.
- **Modo manual en un iPhone real**: compila y funciona en el simulador con la cámara simulada. Queda
  por ver en dispositivo: si la salida admite profundidad a 48 MP (`perPhoto`) o hay que alternar; el Bayer RAW; el rumbo
  de la guía con el teléfono en mano; el ritmo del disparo automático; la vista previa en vivo con la cámara real
  (añade una salida de vídeo solo mientras hay un Mac enlazado); el reparto por AirDrop de la carpeta; y la convención de
  la gravedad que espera `PhotogrammetrySample` (interruptor *Usar gravedad*). Del enlace cifrado, en dispositivo: el
  enlace sin Wi‑Fi común (AWDL, punto a punto), donde la dirección que encuentra `TransferClient.locate` es IPv6 local.
- ReconStudio rediseñado (barra lateral con estados, inspector, capas del visor, Liquid Glass): revisado en pantalla con
  escaneos sintéticos; el flujo completo iPhone guiado → «Terminar» → proceso automático → aviso, solo con datos
  sintéticos (`scanit synth --arkit` + `scanit auto`), no con una captura guiada real.
- El panel de IA y el visor en vivo: probados con copias de escaneos reales y un cliente MCP de prueba; falta verlos con Codex y Gemini.
- Con fotos reales: los umbrales de memoria (`ReconSettings.defaults`) y la matriz de benchmarks (`scanit bench`).
