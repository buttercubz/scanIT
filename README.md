# scanIT — fotogrametría iPhone → Mac

Dos apps nativas Swift que se comunican solo a través de una **carpeta de sesión con `session.json`**:

- **CaptureApp** (iOS 18): captura determinista con la gran angular física (foco, exposición y balance de blancos bloqueados, flash apagado), HEIF 48 MP o Bayer RAW 12 MP, HUD de anillos con cobertura por guiñada, QA de nitidez en vivo con MPS, máscaras de Vision y envío por Wi‑Fi (Bonjour + SHA‑256).
  **Modo combinado con LiDAR** en iPhone/iPad Pro: cada toma (o una de cada N, si el formato de 48 MP no admite profundidad) guarda también su profundidad LiDAR y los intrínsecos de la cámara.
- **ReconStudio** (macOS 15): recepción Wi‑Fi, QA y poda en GPU (MPS), reconstrucción con `PhotogrammetrySession` con todos sus parámetros, monitor de `.automaticDownsampling`, **escala métrica automática con la hoja de calibración o con LiDAR**, verificación con calibre (2 puntos) y STL en milímetros apoyado como estaba la pieza.
- **`scanit`** (CLI): lo mismo sin interfaz, para benchmarks y para trabajar sin Xcode.

## Estructura

```
Packages/ScanCore    contrato de sesión, SHA-256, grafo MPS, máscaras Vision, profundidad, OBJ/STL, BVH,
                     estimador de escala LiDAR, protocolo Wi-Fi (iOS + macOS)
Packages/ReconKit    ReconEngine (PhotogrammetrySession, poda, fusión LiDAR, STL), ReconStudioUI, scanit
Apps/CaptureApp      app de iPhone (SwiftUI + AVFoundation)
Apps/ReconStudio     punto de entrada de la app de Mac
project.yml          proyecto Xcode (XcodeGen)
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
swift run reconstudio                               # la app de Mac, sin empaquetar
```

`scanit synth <carpeta> [--sheet --print-scale 0.985,0.992] [--no-depth]` genera una sesión sintética (render SceneKit,
profundidad exacta, hoja mal impresa a propósito) con verdad de terreno en `truth/`.

## Con Xcode 26+

```bash
brew install xcodegen
xcodegen generate
open scanIT.xcodeproj
```

Pon tu equipo en *Signing & Capabilities* (sirve el equipo personal gratuito) y activa el Modo de desarrollador en el iPhone.
El simulador no tiene cámara: CaptureApp se prueba en el dispositivo.

Flujo: ReconStudio muestra un código de 6 dígitos → en el iPhone, *Enviar al Mac*, escribe el código y elige el Mac →
QA y poda → Reconstruir → pestaña *Modelo, escala y STL*.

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

## Pendiente de verificar

- **CaptureApp no se ha compilado**: necesita Xcode (el SDK de iOS no viene con las Command Line Tools). La lógica
  multiplataforma que usa (máscaras, profundidad, protocolo, MPS) sí está compilada y probada en ScanCore.
- En dispositivo real: si el formato de 48 MP admite profundidad (`perPhoto`) o se alterna; los ajustes de Bayer RAW;
  el reparto de AirDrop de la carpeta; y la convención de la gravedad que espera `PhotogrammetrySample` (interruptor *Usar gravedad*).
- El asistente con proveedores reales: los adaptadores de Claude, OpenAI y Gemini están probados con respuestas grabadas,
  no con las APIs (no había claves). La primera revisión real conviene hacerla con `scanit assist` y mirar el informe.
- Con fotos reales: los umbrales de memoria (`ReconSettings.defaults`) y la matriz de benchmarks (`scanit bench`).
