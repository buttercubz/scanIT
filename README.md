# scanIT — fotogrametría iPhone → Mac

Dos apps nativas Swift que se comunican solo a través de una **carpeta de sesión con `session.json`**:

- **CaptureApp** (iOS 18): captura determinista con la gran angular física (foco, exposición y balance de blancos bloqueados, flash apagado), HEIF 48 MP o Bayer RAW 12 MP, HUD de anillos con cobertura por rumbo, **disparo automático** (dispara sola cuando el teléfono está quieto en una dirección sin foto), QA de nitidez en vivo con MPS, máscaras de Vision y envío por Wi‑Fi (Bonjour + SHA‑256).
  **Modo combinado con LiDAR** en iPhone/iPad Pro: cada toma (o una de cada N, si la salida no admite profundidad a 48 MP) guarda también su profundidad LiDAR y los intrínsecos de la cámara.
- **ReconStudio** (macOS 15): recepción Wi‑Fi, QA y poda en GPU (MPS), reconstrucción con `PhotogrammetrySession` con todos sus parámetros, monitor de `.automaticDownsampling`, **escala métrica automática con la hoja de calibración o con LiDAR**, verificación con calibre (2 puntos) y STL en milímetros apoyado como estaba la pieza.
- **Enlace en vivo** entre los dos: mientras capturas, el Mac ve la cámara del iPhone, recibe cada foto al momento y reconstruye
  una vista previa 3D cada pocas tomas; el iPhone recibe de vuelta la cobertura y qué zonas faltan.
- **`scanit`** (CLI): lo mismo sin interfaz, para benchmarks y para trabajar sin Xcode.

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

1. Genera el PDF (`scanit sheet hoja.pdf --paper a4|letter` o el botón de ReconStudio) e imprímelo **al 100 %**.
2. Mide con el calibre la distancia entre las cruces A–B y C–D (nominal 140 mm). Las impresoras se desvían 0,5–1,5 %
   y a veces distinto en cada eje; la app lo corrige con estas dos medidas.
3. Apoya la pieza en el recuadro y captura como siempre (la hoja plana y quieta). Para la pasada volteada, retira la hoja.
4. Tras reconstruir, ReconStudio/`scanit` detecta los 8 códigos QR con Vision, los triangula con las poses de RealityKit,
   estima la focal con un ajuste conjunto (Levenberg–Marquardt) que trata la hoja como cuerpo rígido y obtiene escala,
   residuo de la hoja en mm, deformación H/V y el plano de la hoja: el STL sale apoyado en la cama como en la captura.

## Enlace en vivo iPhone ↔ Mac

1. En ReconStudio, el receptor Wi‑Fi muestra un código de 6 dígitos.
2. En el iPhone, botón del Mac (arriba a la derecha) → escribe el código → elige tu Mac. Queda recordado: la próxima vez
   se enlaza solo en cuanto ambos están en la misma red.
3. Captura como siempre. Mientras tanto:
   - **El Mac ve la cámara** (~8 fotogramas/s a 640 px), los anillos cubiertos y el último mensaje del iPhone.
   - **Cada foto sube al guardarse** (con su profundidad y su máscara), verificada por SHA‑256. Al terminar de fotografiar,
     la sesión ya está completa en el Mac. Si la Wi‑Fi se corta, al volver solo sube lo que falte.
   - **Vista previa 3D**: con 12 fotos, y después cada ~8 fotos nuevas, el Mac reconstruye un modelo rápido (detalle
     `preview`, fotos a 1600 px: 3–10 s), calcula qué partes han visto menos de 3 cámaras y lo convierte en avisos:
     «Zona poco vista: lado −X (40 cm²)», «Falta la parte de arriba: haz el anillo Superior», «3 fotos sin alinear».
   - **El iPhone recibe** el recuento de fotos ya en el Mac, el porcentaje de cobertura, el tamaño aproximado de la pieza
     (si hay LiDAR u hoja) y el mapa de cobertura (verde / naranja / rojo) para ver el hueco con la pieza aún en la mesa.

Todo queda en `exports/live/` de la sesión: no toca el modelo final ni las escalas. Lo que el Mac haya editado en una sesión
(fotos excluidas, calibración, cotas) se conserva cuando el iPhone vuelve a enviarla o sigue sincronizando.

Sin iPhone se puede probar igual: la app en el **simulador de iOS** usa una cámara simulada (una pieza sintética sobre la
hoja de calibración, con "LiDAR" exacto) y recorre los anillos sola con el disparo automático; y por terminal,
`scanit serve <carpeta>` hace de Mac y `scanit live-send <sesión> --code … --port …` hace de iPhone.

### Seguridad del enlace

Todo el enlace (vista previa, fotos, avisos) va **cifrado** con TLS 1.2 y una clave precompartida que el iPhone y el Mac
derivan del código (HKDF‑SHA256, suite `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`). El código no viaja nunca: si no
coincide, el handshake falla y el iPhone dice «Código de emparejamiento incorrecto» (y no reintenta solo con ese código).
El receptor solo acepta equipos de la red local; tras 5 códigos erróneos en un minuto corta toda conexión durante 30 s
antes del handshake, incluso con el código bueno, para no confirmar un acierto. No hay reanudación de sesiones TLS: al
regenerar el código en ReconStudio, un iPhone que ya estaba enlazado necesita el nuevo.

**El límite real:** 6 dígitos son un millón de combinaciones. Quien solo escucha la Wi‑Fi no puede probarlas (la parte
ECDHE lo impide), pero alguien en tu red que se haga pasar por tu Mac (anunciando su nombre por Bonjour) y consiga que tu
iPhone se le conecte se queda con un handshake con el que probar el millón de códigos sin conexión en segundos, y después
entrar en el Mac de verdad. Protege frente a curiosos en la misma red, no frente a un atacante decidido. En una red que
no controlas, regenera el código al terminar. (Un intercambio de claves con contraseña, tipo SPAKE2, cerraría ese hueco;
no está hecho.)

## Diagnóstico y asistente con LLM

- **Diagnóstico** (sin LLM, `scanit diagnose` o pestaña *Diagnóstico*): huecos y piezas sueltas de la malla, caras planas y
  cilindros detectados (agujeros/resaltes con Ø), cobertura de cámaras (zonas poco vistas, p. ej. la base sin pasada volteada),
  comprobación de **cotas conocidas** (diámetro, espesor, distancia, longitud total) y una lista de problemas por reglas con su
  recomendación. Todo en mm y en el mismo sistema que el STL. Vistas renderizadas en `exports/diagnostics/`.
- **Asistente** (pestaña *Asistente* o `scanit assist`): Claude, OpenAI o Gemini revisan el informe, renders y (si lo permites)
  fotos reducidas; piden más vistas con herramientas de solo lectura, priorizan hallazgos citando IDs (`Z1`, `H1`, `C1`, `D2`…),
  proponen qué repetir y qué rasgo corresponde a cada cota sin referencia (lo confirmas tú). No edita la malla.
  Claves en el Llavero de macOS (o `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` / `GEMINI_API_KEY` en la CLI); modelo por defecto
  `claude-opus-5-5`, los de OpenAI/Gemini se eligen de la lista en vivo (`--list-models`). Coste estimado por revisión con
  Claude Opus 5.5: unos 25 000 tokens de entrada (~0,10–0,15 $).

## Sin Xcode (solo Command Line Tools)

```bash
./scripts/test.sh                                   # tests de ScanCore y ReconKit
cd Packages/ReconKit && swift build -c release
.build/release/scanit info                          # disponibilidad y límites de PhotogrammetrySession en este Mac
.build/release/scanit import ~/Fotos/pieza ~/Sesiones/pieza    # fotos sueltas (AirDrop/app Cámara) → sesión
.build/release/scanit qa ~/Sesiones/pieza --prune
.build/release/scanit recon ~/Sesiones/pieza        # ajustes por defecto según la memoria del Mac
.build/release/scanit markers ~/Sesiones/pieza --sheet-h 139.6 --sheet-v 140.2   # escala por la hoja
.build/release/scanit calibrate ~/Sesiones/pieza --a x,y,z --b x,y,z --mm 50.0
.build/release/scanit stl ~/Sesiones/pieza
.build/release/scanit dims ~/Sesiones/pieza add --name "Alto" --kind overall --nominal 42.0 --axis z
.build/release/scanit diagnose ~/Sesiones/pieza
.build/release/scanit assist ~/Sesiones/pieza --provider claude          # requiere clave
.build/release/scanit preview ~/Sesiones/pieza      # vista previa 3D rápida + cobertura (lo que hace el enlace en vivo)
.build/release/scanit serve ~/Sesiones --code 123456                     # receptor sin interfaz, con vista previa en vivo
swift run -c release reconstudio                    # la app de Mac, sin empaquetar
```

Usa siempre `-c release` para trabajar de verdad: en depuración el análisis de mallas grandes es unas 20 veces más lento
(un diagnóstico de 1 M de triángulos pasa de ~5 s a más de un minuto).

`scanit synth <carpeta> [--sheet --print-scale 0.985,0.992] [--no-depth]` genera una sesión sintética (render SceneKit,
profundidad exacta, hoja mal impresa a propósito) con verdad de terreno en `truth/`.

## Con Xcode 26+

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

Lo que queda es geometría de la malla de RealityKit (ligeramente inflada), no calibración.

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

## Pendiente de verificar

- **CaptureApp compila y funciona en el simulador con la cámara simulada, pero no se ha probado en un iPhone real.** Queda
  por ver en dispositivo: si la salida admite profundidad a 48 MP (`perPhoto`) o hay que alternar; el Bayer RAW; el rumbo
  de la guía con el teléfono en mano; el ritmo del disparo automático; la vista previa en vivo con la cámara real
  (añade una salida de vídeo solo mientras hay un Mac enlazado); el reparto por AirDrop de la carpeta; y la convención de
  la gravedad que espera `PhotogrammetrySample` (interruptor *Usar gravedad*). Del enlace cifrado, en dispositivo: el
  enlace sin Wi‑Fi común (AWDL, punto a punto), donde la dirección que encuentra `TransferClient.locate` es IPv6 local.
- Los paneles nuevos de ReconStudio (*En vivo*, avisos con acción, transferencias incompletas) están probados por su
  comportamiento (la app real recibió, reconstruyó y respondió), pero su aspecto no se ha revisado en pantalla.
- El asistente con proveedores reales: los adaptadores de Claude, OpenAI y Gemini están probados con respuestas grabadas,
  no con las APIs (no había claves). La primera revisión real conviene hacerla con `scanit assist` y mirar el informe.
- Con fotos reales: los umbrales de memoria (`ReconSettings.defaults`) y la matriz de benchmarks (`scanit bench`).
