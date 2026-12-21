# Revisión continua de scanIT

Bitácora de la revisión en bucle de las dos apps: una vuelta por área (rotando), con lo encontrado, lo cambiado y lo que
queda. Cada vuelta acaba con `./scripts/test.sh` y las compilaciones de Xcode sin avisos, y un commit.

Áreas, en orden de rotación:

1. Captura guiada del iPhone (ARKit, cúpula, disparo, silueta)
2. Modo manual del iPhone
3. Enlace y transferencia iPhone ↔ Mac
4. Proceso automático del Mac (poda, reconstrucción, escala ARKit/hoja, recorte, STL)
5. Visor 3D y capas del Mac
6. Inspector, escala y exportación
7. Diagnóstico y asistente
8. Guías y textos de la interfaz

---

## Vuelta 1 · Captura guiada del iPhone (18 dic. 2026)

**Encontrado y arreglado**

- **Fotos movidas con poca luz.** El disparo automático admitía 22 °/s de giro y 0,15 m/s de desplazamiento, fuera cual
  fuera la exposición; a 30 cm, 0,15 m/s ya son ~28 °/s de imagen. Ahora mide la *velocidad de la imagen* (giro +
  desplazamiento visto desde la pieza) y el límite sale de la exposición bloqueada y la focal de la foto: ≤ 4 px de
  trepidación, entre 6 y 22 °/s (`GuidedShutter.Configuration.limitMotionBlur`).
- **El temblor de la pose de ARKit podía impedir disparar** (velocidad fotograma a fotograma). Ahora se compara con los
  fotogramas de hace 0,1–0,3 s y se toma la mediana: un movimiento real sale en todas las parejas, el temblor no; y un
  paso brusco sigue detectándose (test con «mover y parar»).
- **Interrupciones** (llamada, otra app): ARKit puede empezar un mundo nuevo y mezclar poses de dos mundos en una pasada
  estropeaba la escala y el recorte del Mac. Ahora se cierra la pasada, se reinicia el mundo y se pide volver a apuntar
  («Seguir»); las fotos hechas se conservan en su pasada. En el simulador, mandar la app al fondo hace lo mismo
  (probado: pasada 1 con 15 fotos, pasada 2 con 7).
- **Al voltear la pieza se desbloqueaba la óptica**: la segunda pasada podía salir con otra exposición y otro color. Ahora
  sigue bloqueada hasta terminar.
- **Tocar para elegir la pieza** suponía imagen 3:4; el formato de alta resolución de ARKit puede ser 16:9. Ahora usa la
  relación de aspecto real.
- **Poca luz**: aviso en pantalla con la estimación de luz de ARKit.
- **VoiceOver**: se anuncia cada foto («Foto 12 de 60») y el final de la cúpula.
- **Calor**: con el iPhone caliente (estado térmico serio o crítico) el contorno en vivo se refresca 3 veces menos.
- Interfaz: la cápsula del Mac dice «Código incorrecto» cuando el Mac rechazó el código (antes «Sin conexión»); la
  indicación dice «Toca «Seguir»» cuando se continúa un escaneo; la guía cierra con el botón ✕ como el resto de hojas.

**Verificado**: 94 + 41 tests (2 nuevos: límite según exposición y tolerancia al temblor), compilaciones de CaptureApp
(simulador e iOS genérico) y ReconStudio sin avisos; en el simulador, cúpula completa (60 fotos en 59 s) con el disparo
más exigente, interrupción y continuación en una pasada nueva.

**Pendiente**

- Todo lo de ARKit real (resolución de foto, estimación de luz, exposición bloqueada, interrupciones) solo se puede
  confirmar en el iPhone.
- Una pasada nueva tras una interrupción empieza la cúpula desde cero (el rumbo de un mundo nuevo no se puede casar con el
  anterior); se podría recuperar con la relocalización de ARKit (`sessionShouldAttemptRelocalization`).

---

## Vuelta 2 · Modo manual del iPhone (18 dic. 2026)

**Encontrado y arreglado**

- **El anillo marcado no era el que se fotografiaba.** En el escaneo real del usuario (41 fotos), el anillo «Bajo» tenía
  fotos con la cámara entre −55° y +1°: la app sugería «→ parece 45°» pero no cambiaba, y cambiarlo a mano en cada vuelta
  es incómodo. Ahora el anillo sigue la inclinación (bajo, 45°, superior) con histéresis de 5° y 0,8 s sostenidos, con un
  toque háptico; volteada y detalle se siguen eligiendo a mano. Se puede desactivar en Ajustes › Cámara
  (`RingFollower`, con test).
- **Disparo automático sin tener en cuenta la exposición**: 0,10 rad/s fijos son ~10 px de trepidación a 48 MP y 1/60 s.
  Ahora el límite sale de la exposición bloqueada y la focal (8 px a 48 MP, entre 0,04 y 0,10 rad/s;
  `AutoShutter.Configuration.limitMotionBlur`, con test). La focal equivalente se calcula del campo de visión del formato
  y queda en `session.json` (`camera.focalLength35mmEquivalent`).
- **La vista previa se congelaba sin explicación** si otra app tomaba la cámara o el sistema la pausaba por calor. Ahora
  se avisa del motivo («Otra app está usando la cámara», «El iPhone está demasiado caliente…»), no se dispara mientras
  tanto y se avisa al volver; con presión térmica seria se avisa antes de que pare.
- **Batería**: el giroscopio a 60 Hz seguía encendido en el modo guiado (donde la pose la da ARKit); ahora solo funciona
  en el manual.
- **VoiceOver**: la tarjeta de cobertura se lee entera («Anillo bajo: 12 fotos, 8 de 24 direcciones cubiertas») y cada
  foto se anuncia.

**Verificado**: 96 + 41 tests (2 nuevos), CaptureApp (simulador e iOS genérico) y ReconStudio sin avisos.

**Pendiente**

- Revisión visual del modo manual en el simulador (el usuario lo estaba usando en ese momento) y prueba en el iPhone del
  anillo automático con el teléfono en mano.
- La foto de 48 MP con prioridad de calidad tarda ~1–2 s: se podría ofrecer un perfil «rápido» (calidad equilibrada) para
  tandas largas.

## Flujo de calibración con la hoja (petición del usuario)

Antes la hoja exigía saber que existía un PDF en un menú del Mac, imprimirlo bien y teclear A–B y C–D en el inspector;
nada confirmaba que la hoja se viera ni qué precisión se lograba.

- **Asistente en el iPhone** (`SheetWizardView`): imprimir (A4/Carta, `UIPrintInteractionController` o compartir el PDF),
  medir (dibujo de la hoja con A, B, C y D marcados; campos con el separador decimal del dispositivo, barra «Siguiente
  campo» / «OK» sobre el teclado y comprobación al vuelo) y guardar. Se abre desde Ajustes › Hoja de calibración o
  tocando el aviso al apuntar. Las medidas se guardan una vez y van en `session.json` (`calibrationSheet`) de cada escaneo.
- **Confirmación antes de empezar**: mientras se apunta, el iPhone busca los códigos de la hoja una vez por segundo
  (`detectSheet`, Vision sobre el fotograma de ARKit). Aviso verde «Hoja de calibración detectada · escala ±0,2 %»,
  naranja «Hoja detectada sin medir · Medir ahora» o, con la pieza volteada, «Retira la hoja». En el simulador Vision no
  puede crear el lector de códigos, así que la escena sintética calcula qué códigos se verían
  (`SyntheticScene.visibleSheetMarkers`, con test contra el detector real en macOS).
- **Asistente en el Mac** (`SheetWizardSheet`, Archivo › Hoja de calibración… ⇧⌘K y botón en Escala): imprimir a tamaño
  real con PDFKit (`pageScaleNone`), medir con la misma comprobación y guardar; «Cancelar» restaura lo anterior. El Mac
  adopta las medidas que lleguen del iPhone si aún no tiene las suyas.
- **Precisión lograda** (`ScalePrecision`): tarjeta «Precisión estimada» en Escala con ±% y ±mm sobre el lado mayor del
  STL, y también en el registro, la notificación y el estado que recibe el iPhone («STL listo en el Mac · … · ±0,27 mm»).
  Se basa en la hoja que usó el cálculo (no en la de ahora) y, si la hoja se midió después, ofrece «Recalcular la escala
  con la hoja medida» (±1,2 % → ±0,2 % en la sesión sintética). El aviso de fuentes que no cuadran solo salta por encima
  de 2σ combinada: ARKit a un 1,2 % de la hoja es normal; a un 4 %, no.

Encontrado al probarlo en el simulador y en la copia de pruebas del Mac:

- Con el teclado abierto los campos quedaban debajo y se escribía en el que no era → campos encima del dibujo y barra
  sobre el teclado; la barra de pasos se oculta mientras se teclea (tapaba el «OK»).
- El puntito de páginas tapaba el pie de texto y «Compartir PDF» partía en dos líneas.
- Los porcentajes salían con punto («0.9 %») en unos textos y con coma en otros.
- La predicción de la hoja en el simulador marcaba códigos cortados por el borde o demasiado oblicuos que Vision no lee.

**Verificado**: 100 + 41 tests (4 nuevos), CaptureApp (simulador e iOS genérico) y ReconStudio sin avisos; recorrido
completo del asistente en el simulador (aviso naranja → medir → aviso verde) y en la copia de pruebas del Mac
(asistente, tarjeta de precisión, recalcular).

**Pendiente**

- Probar en el iPhone real la detección de la hoja con luz normal y la impresión desde el diálogo de iOS (que no
  escale el PDF).
- La hoja detectada solo se confirma al apuntar; durante la captura no se comprueba que siga visible.

## Vuelta 3 — enlace y transferencia iPhone↔Mac

Revisado: `LiveLink`, `TransferNetwork` (TLS-PSK, servidor, envío), `TransferReceiver` (reanudación, SHA-256, disco
lleno, rutas) y la parte del enlace de `CaptureModel` (búsqueda, reconexión, subida, envío manual). El receptor del Mac
está bien; los problemas estaban en cómo el iPhone pedía las subidas.

- **Cada foto nueva cortaba la subida en marcha.** `requestSync()` cancelaba la tarea anterior, y la cancelación cerraba
  la conexión de archivos a mitad de archivo. Se reanudaba desde el `.part`, pero con fotos de 48 MP en un iPhone real
  eran reconexiones (con su handshake) continuas. Ahora hay una cola (`SyncQueue`, en ScanCore, con tests): pedir una
  subida solo anota la sesión; una única tarea sube de una en una y recoge lo anotado al acabar.
- **«Terminar» → «Nuevo escaneo» podía dejar el escaneo a medias en el Mac**, y entonces no se procesaba nunca: el
  reintento se rendía en cuanto cambiaba la sesión abierta y la primera foto del escaneo nuevo cancelaba lo que quedaba
  del anterior. Ahora un escaneo sigue en la cola hasta que el Mac lo confirma entero, aunque empieces otro.
- **Si la app se cerraba antes de acabar de subir, nada lo retomaba.** La cola se guarda (por nombre de carpeta, que
  sobrevive a las actualizaciones de la app) y se repasa entera al reconectar.
- **Una sesión que falla ya no bloquea a las demás**: pasa al final de la cola, con espera creciente hasta 30 s.
- **El «Código incorrecto» de un Mac bloqueaba para siempre la reconexión con otro.** El código rechazado se guardaba
  sin el Mac y no se borraba al conectar bien: tras probar el código con otro Mac de la red, el iPhone no volvía a
  conectarse solo con el suyo y la píldora decía «Código incorrecto» con el código bueno. Ahora es por Mac y se borra
  al conectar.
- **Textos**: al terminar sin el Mac a la vista ya no dice «Envíalas desde Sesiones», sino que se subirán solas a
  «Mac» en cuanto esté a la vista. El envío manual de una sesión que el enlace ya está subiendo se rechaza para
  cualquier sesión de la cola, no solo la abierta (dos envíos a la vez escribirían el mismo `.part`).
- **Pruebas**: `-serviceName` como argumento de arranque de ReconStudio, para que la copia de pruebas se anuncie con
  otro nombre y el simulador no llame a la ReconStudio real.

**Verificado**: 105 + 41 tests (5 nuevos), CaptureApp (simulador e iOS genérico) y ReconStudio sin avisos. De extremo a
extremo con el simulador y la copia de pruebas: captura guiada con el Mac al día («45 en el Mac» con 45 fotos); Mac
cerrado a mitad (tenía 52 de 60), «Terminar» sin Mac, simulador apagado y vuelto a arrancar con la app nueva, Mac de
vuelta → las 8 fotos y el manifest llegaron solos en ~2 s, el Mac hizo el STL sin tocar nada (110,1 × 95,3 × 83,2 mm,
escala de la hoja con las medidas tecleadas en el iPhone) y la cola quedó vacía.

**Pendiente**

- Tras reiniciar la app, el iPhone no muestra el estado del Mac («Procesando…», «STL listo») del escaneo que terminó
  antes de cerrarla: `lastFinished` solo vive en memoria.
- Los estados en vivo salen en tareas sueltas (`pushState`); su orden de llegada no está garantizado (inocuo: el Mac
  pinta el último, pero podría pintar uno anterior un instante).

## Vuelta 4 — proceso automático del Mac

Revisado: `AutoPipeline` (calidad y poda, reconstrucción, escalas, recorte, diagnóstico, STL), su cola en `StudioModel`
y lo que pasa con el STL después.

- **El STL no seguía a la escala.** Si después del proceso cambiaba la escala (recalcular con la hoja medida, el
  calibre, preferir otra fuente), `exports/part_scaled_mm.stl` y el tamaño de la barra inferior se quedaban con la
  escala vieja mientras el inspector ya mostraba la nueva: «Mostrar el STL» daba un archivo con la escala equivocada y
  solo ⌘E lo arreglaba. Ahora se detecta (`AutoPipeline.stlScaleIsStale`, comparando con la escala anotada en
  `auto.json`) y el STL se rehace solo en un segundo, sin reconstruir (`AutoPipeline.refreshSTL`); se avisa en el
  registro y, si el iPhone mira ese escaneo, le llega el tamaño bueno. Si falla, no se reintenta con la misma escala.
  Con test.
- **Aviso de fuentes de escala con umbral fijo del 2 %**: avisaba de ARKit a un 2,5 % de la hoja (normal: ARKit es
  ±1,5 %) y callaba LiDAR a un 1,5 % (anormal: ±0,5 %). Ahora usa el mismo criterio que el inspector (2σ combinada).
- **«ARKit ±0.5 %» en el paso de escala** era la dispersión de la trayectoria, no su precisión (±1,5 % como poco), y
  con punto decimal: ahora «ARKit ±1,5 %».
- **Rendimiento**: el diagnóstico parecía tardar 12 s de 29 s, pero era la compilación de depuración; optimizada tarda
  0,2 s. Sin cambios.

**Verificado**: 105 + 42 tests (1 nuevo), CaptureApp (simulador e iOS genérico) y ReconStudio sin avisos; `scanit auto`
sobre una sesión sintética con ARKit un 2,5 % desviado: 32 s, STL 110,0 × 95,3 × 80,1 mm por la hoja, sin avisos falsos.

**Pendiente**

- Ver en la app del Mac el STL rehaciéndose al cambiar «Preferir» (el usuario estaba usando el ratón; cubierto por el
  test del motor).

## Borrar escaneos (petición del usuario)

«No puedo borrar escaneos en las apps»:

- **iPhone**: solo se podía deslizando una fila a la izquierda en la bandeja, sin ninguna pista y sin confirmar.
  Ahora además: «Seleccionar» para borrar varios, mantener pulsado, y «Borrar escaneo» dentro de cada escaneo; siempre
  con confirmación que dice qué se pierde (las fotos del iPhone, para siempre; la copia del Mac no se toca) y avisa si
  aún no ha terminado de subirse al Mac. Borrar el escaneo abierto lo cierra como «Nuevo escaneo»; si se estaba
  enviando a mano, se cancela el envío.
- **Mac**: no había forma de borrar un escaneo. Ahora «Mover a la Papelera» en el clic derecho de la barra lateral, en
  Sesión (⌘⌫) y con la tecla ⌫ en la lista, con «Deshacer» en el aviso; se elige el siguiente de la lista. No se deja
  mientras se procesa (ofrece «Cancelar proceso») ni mientras llega del iPhone.
- Guías actualizadas en las dos apps.

**Verificado**: tests y las tres compilaciones sin avisos; en el simulador, borrar dos con «Seleccionar» (confirmación y
lista al día) y el deslizamiento; en la copia de pruebas del Mac, Sesión › Mover a la Papelera y «Deshacer» con dos
escaneos de prueba.

**Pendiente**: si se borra en el Mac un escaneo que el iPhone aún tiene en su cola de subida, al reconectar el iPhone
lo vuelve a subir.

## Ventana pequeña en el Mac (petición del usuario)

«Se rompe al hacer la ventana pequeña, sobre todo en Asistente». Con la ventana al mínimo (1100 px) y barra lateral e
inspector abiertos, al centro le quedaban ~470–550 px:

- **Asistente**: dos columnas con mínimos de 380 + 420 px empujaban la barra lateral y el inspector fuera de la
  ventana (cortados). Ahora, con sitio, dos columnas (mínimos 320 + 320); si no caben, un selector «Revisión ·
  Conversación» arriba y una columna (como Mail o Notas en una ventana estrecha).
- **En vivo**: cámara + vista previa (340 + 400 px) hacían lo mismo. Ahora caben juntas desde 660 px y, si no, selector
  «Cámara · Vista previa 3D». El inspector, que en vivo solo decía «Sin selección», se oculta y la captura gana el
  espacio (su botón se desactiva); al volver al escaneo reaparece si estaba abierto.
- **Fotos**: «Analizar y podar», «Solo analizar» e «Incluir todas» salían cortados («Anali…»): con títulos si caben y
  solo iconos (con ayuda y nombre para VoiceOver) si no; el contador pasa a «60/60».
- **Diagnóstico**: «Malla» y «Cobertura» se apilan cuando no caben lado a lado.
- **Barra de herramientas**: por debajo de 1120 px el selector de vistas muestra solo iconos; antes «Procesar» y el
  botón del inspector se escondían tras «»». (Un segmento de macOS solo respeta los estilos de etiqueta del sistema.)
- **Modelo**: la cápsula de medidas no parte en dos líneas: si no cabe, se quita la fuente de la escala (está en el
  inspector).
- Con todo esto la ventana puede ser más pequeña: mínimo 980 × 640 (antes 1100 × 700).

**Verificado**: tests y ReconStudio sin avisos; en la copia de pruebas, a 980 px de ancho, Modelo, Fotos, Diagnóstico,
Asistente (Revisión y Conversación) y En vivo sin cortes ni barra lateral/inspector empujados, y a 1512 px las dos
columnas y el selector con títulos.

## Vuelta 5 — visor 3D y capas del Mac

Revisado: `ModelViewer` (`OrbitARView`, construcción de entidades) y `ModelStage` (capas, carga, puntos).

- **Con «Pieza aislada» (la capa por defecto) los puntos se elegían sobre la malla entera**, mesa incluida: un clic en
  el hueco donde estaba la mesa marcaba un punto en la mesa invisible y la medida A–B salía mal. Ahora se eligen sobre
  la malla que se ve (`pickRays`, la pieza aislada, en las mismas coordenadas).
- **Los marcadores se rehacían en cada redibujado** (`setMarkers` en cada `updateNSView`, que durante el proceso llega
  muchas veces por segundo): ahora solo si cambian.
- **Desplazar la vista**: ⌥ + arrastrar, o botón derecho; antes solo se podía girar alrededor del centro. «Encuadrar»
  vuelve al centro.
- **Teclado y VoiceOver**: flechas para girar (⌥ + flechas desplaza), + y − para acercar; el visor se anuncia como
  «Modelo 3D de …» con cómo se maneja.
- **Modo claro/oscuro**: el fondo se fijaba al abrir; ahora sigue al cambio de apariencia.

**Verificado**: tests y las tres compilaciones sin avisos; en la copia de pruebas, un punto sobre la pieza aislada cae
en su superficie y las flechas giran el modelo con el marcador encima.

**Pendiente**: las teclas + y − no se pudieron probar con la app en segundo plano (limitación de la herramienta).

## Vuelta 6 — inspector: escala y exportación (Mac)

Revisado: `ScalePane`, `SheetSection`, `ExportPane` y `exportSTL`.

- **Las otras fuentes de escala se pintaban con umbrales fijos (0,5 % / 2 %)**: ARKit a un 2,5 % de la hoja salía en
  rojo, y es normal para ARKit. Ahora el color sale de lo esperable entre las dos fuentes
  (`ScalePrecision.expectedDifference`, 2σ: verde dentro, naranja hasta 3σ, rojo más allá), con el porcentaje con
  coma y una ayuda que dice hasta cuánto es normal. Con test.
- **Cambiar «Aislar la pieza» o «Apoyar como estaba sobre la hoja» no rehacía el STL guardado**: la vuelta 4 solo
  cubría la escala. Ahora los dos interruptores rehacen el STL en un segundo (`rebuildSTL`, compartido con la escala)
  y lo anotan en `auto.json`.
- **«Exportar STL» no preguntaba dónde guardar**: escribía `part_scaled_mm.stl` dentro de Application Support y lo
  enseñaba en el Finder. Ahora abre el panel de guardar con el nombre del escaneo (`Pieza 2026-12-18 10.36.stl`), dice
  si tiene escala métrica y ofrece «Mostrar» al terminar. La copia del proceso sigue en `exports/`.
- Guía del Mac actualizada.

**Verificado**: tests y las tres compilaciones sin avisos; en la copia de pruebas, ARKit a un 2,5 % de la hoja en
verde, «Aislar la pieza» apagado → «STL actualizado con la malla entera» y `auto.json` con `cropped: false`, y el panel
de exportar con el nombre del escaneo (cancelado, sin guardar nada).

## El asistente borraba sus resultados (petición del usuario)

«Probé la IA, estaba mostrando resultados y de un momento a otro se quitó todo». En la biblioteca: la revisión empezó
a las 11:39:46 (`diagnostics.json`), `session.json` se reescribió a las 11:45:27 con `preferredScaleSource` = la misma
fuente que ya mandaba, y nunca se guardó `assistant_report.json`: la revisión se cortó a medias.

- **Causa**: `AssistantModel.invalidate` (llamado por casi cualquier cambio del inspector: escala preferida, calibre,
  cotas, recorte, orientación, escala por hoja o LiDAR, fin de un proceso) cancelaba la revisión en marcha y vaciaba
  conversación, hallazgos e informe. Y el selector «Preferir» guardaba aunque se eligiera la fuente que ya mandaba.
  Cambiar de sesión hacía lo mismo.
- **Ahora**: el estado del asistente es por sesión (`FolderState`). Un cambio en los datos no borra nada: marca lo que
  se ve como «de antes» (aviso naranja y «Revisar de nuevo»; en Diagnóstico, «Generar diagnóstico») y la siguiente
  revisión recalcula. Cambiar de sesión aparca la conversación (una revisión en marcha sigue y guarda su informe) y
  volver la recupera. La conversación se guarda en `exports/assistant_chat.json` (sin imágenes), así que también
  sobrevive a cerrar la app. Volver a poner el mismo valor en el inspector ya no cuenta como cambio
  (`mutateSelected`), y «Preferir» ignora la fuente que ya manda.
- Nuevo objetivo de tests `ReconStudioUITests` (2 tests: un cambio no borra la conversación; ir a otra sesión y
  volver la recupera).

**Verificado**: 105 + 42 + 2 tests y las tres compilaciones sin avisos; en la copia de pruebas, con una conversación
guardada, apagar «Aislar la pieza» la deja a la vista con el aviso «Esta revisión se hizo con los datos de antes».

## Las dos capturas del usuario, el flash y la mejora del Mac (petición del usuario)

**Por qué la segunda captura salió peor** (biblioteca, solo lectura): el aerosol se hizo en modo manual a 48 MP, ISO 160,
con una etiqueta llena de texto y fondo blanco. La segunda (un hub de aluminio gris liso, con su cable, a la sombra del
monitor) se hizo en modo guiado a 12 MP con ISO 3024. Además el iPhone no consiguió situar la pieza al pulsar «Empezar»
(pocos puntos y la mesa sin detectar): la supuso «a 30 cm», sin altura de mesa, y el Mac no tuvo por dónde cortar la base:
la hoja de papel entera acabó en el STL (190 × 178 × 96 mm). La escala por la hoja era buena (0,41 mm de residuo); ARKit,
con esa luz, se desvió un 9,7 %. El flash no ayudaría: se mueve con el teléfono y cada foto sale iluminada distinta.

**Captura**
- Mac: sin mesa del iPhone, corte por el plano de la hoja (conocido por los QR) y cilindro desde ella; el recorte
  guardado se rehace si cambia lo que lo define (`CropVolume.make(…sheet:)`, test con los dos síntomas antiguos).
- iPhone: la hoja sitúa la mesa y, si no se ve la pieza, la pieza (`CalibrationSheet.place`, test); no se empieza a
  ciegas (un segundo «Empezar» sigue igualmente); poca luz por el ISO real del sensor; ISO/exposición/apertura en el EXIF
  de las fotos guiadas; sugerencia del modo manual a 48 MP en piezas pequeñas o lisas. Guía actualizada.

**Asistente**
- Razonamiento visible (Claude `display: summarized`, OpenAI resumen de `reasoning` con vuelta atrás si el modelo no lo
  admite, Gemini `includeThoughts`), pasos en vivo con icono y estado, respuestas con formato y composer nuevo.
- Contexto completo de la sesión en el primer mensaje y en `get_session_context` (captura, ISO, exclusiones, escala con
  incertidumbres, proceso, recorte), y «Qué recibe el asistente» para verlo.
- `propose_action`: cambios que se aplican con un botón (escala, recorte, apoyo, excluir fotos, reprocesar).

**Mac**
- Visor: rejilla de la cama cada 10 mm y caja de la pieza en el sistema del STL; vistas Frente/Lado/Arriba/Iso.
- Biblioteca: búsqueda, orden y miniatura con el render de la pieza.
- Exportar: STL o 3MF, material, contracción y holgura XY, estimación de peso y tiempo, «Abrir en …» y STL para
  arrastrar. Motor nuevo `ReconEngine/Print` (3MF con ZIP propio, ajustes, estimación, laminadores) con tests.

**Reparación para imprimir** (motor nuevo `MeshRepair` en ScanCore, 29 tests): soldar, quitar triángulos rotos y
duplicados, quitar piezas sueltas, orientar caras, tapar huecos de hasta 30 mm (marcando lo inventado) y medir paredes
finas. En el Mac: «Reparar para imprimir» al exportar (sin tocar el modelo de la sesión), «Comprobación para imprimir»
(lista o qué la bloquea), capa «Paredes finas» en el visor; el proceso automático guarda `print_check.json` y el
asistente lo recibe.

**Pendiente**: probar en el iPhone la detección de la hoja como mesa; los identificadores de los laminadores no se pudieron comprobar (no hay ninguno
instalado en este Mac).

## Procesamiento: precisión de la malla (petición del usuario)

**Validación con verdad de terreno** (`scanit compare`: superficie reconstruida − verdad en el sistema de la hoja, con y
sin la posición; una traslación no cambia ninguna cota):

| Escena sintética | Con el recorte de RealityKit | Sin él, malla acotada a la pieza |
|---|---|---|
| Piedra (redondeada, 107 × 93 × 83 mm) | +0,65 mm (laterales +0,91) | **−0,02 mm** (P10 −0,08 · P90 +0,03) |
| Escuadra (70 × 45 × 12 + Ø10 + Ø16) | −0,02 mm · Ø10,03 | **−0,02 mm · Ø9,98 · Ø16,01 · ejes 35,97** |

El «inflado» que se veía venía del recorte automático de RealityKit (`isObjectMaskingEnabled`): en piezas redondeadas
y altas ensancha los laterales 0,4–0,9 mm; quitarlo nunca empeora. En la captura del usuario (hub USB‑C, copia en el
scratchpad) la hoja reconstruida pasó de +1,06 mm a +0,26 mm sobre el papel real.

**Cambios**
- Capturas guiadas: sin el recorte de RealityKit y la malla **acotada a la pieza** en una segunda fase de la misma sesión
  (poses → alineación con ARKit → caja del cilindro de recorte, en el sistema del modelo; el `transform` de `Geometry`
  mueve el modelo de salida, así que no se usa). Sin acotar, los polígonos se iban al entorno (5 150 triángulos para el
  hub frente a 25 990 acotado). Manual: se mantiene el recorte de RealityKit (no hay otro modo de quitar el entorno).
- Hoja reconstruida medida (`SurfaceBias`, `scanit bias`): el corte de la base va por encima de esa capa (mediana +
  3σ + 0,4 mm) y la base baja a ella; las solapas de hoja pegadas al pie se quitan. Hub: de 177 × 177 × 105 mm (con
  el disco de hoja) a 35,9 × 123,4 × 105 mm; escuadra: de 77,6 × 51,1 a 72,7 × 46,9 (placa 70,1 × 45,2).
- Pieza con poca textura: si RealityKit alinea menos del 75 % de las fotos, se repite con `featureSensitivity` alta.
- **Precisión de la pieza** (por escaneo, en `session.json`, Inspector › Exportar): reparar, compensar la superficie
  (con cotas, no o a mano), ajustar escala y superficie a las cotas del calibre (`DimensionFit`, bayesiano: separa escala
  de inflado con una cota exterior y un agujero) y enderezar caras planas y agujeros (`FeatureSnap`; un agujero con cota
  queda exactamente a esa medida). Lo aplican el STL del proceso, el 3MF, la exportación y la estimación; el resumen
  va a `exports/print_prep.json` y al asistente, que puede proponer estos ajustes.
- Motores nuevos en ScanCore (agentes en paralelo, fusionados): `SurfaceOffset` (desplazamiento a inglete), `FeatureSnap`,
  `DimensionFit` (30 tests) y la escuadra sintética `scanit synth --part bracket` (5 tests).

**Seguimiento (petición del usuario)**
- Hub del usuario vuelto a procesar en su biblioteca: 182 s, sin el recorte de RealityKit y acotado; STL 36,2 × 122,7 ×
  104,2 mm, 25 490 triángulos, sin el disco de hoja.
- «Base 0,2 mm baja»: no era el proceso sino la escena sintética, donde el papel estaba 0,2 mm por debajo de la pieza
  (para que no parpadee con la piedra). La escuadra se apoya ahora en el papel: grosor de placa 11,99 mm (nominal 12).
- Tapa de la base reescrita: polígonos con agujeros (un bucle dentro de otro es un agujero pasante y no se tapa; antes se
  cerraba por abajo), bucles que se tocan en un vértice separados y fuera los triángulos tumbados en el plano del corte.
  El hub pasó de 4 huecos sin tapar y 8 aristas compartidas por más de dos caras (todos en la base) a malla cerrada.
- Hallazgo: en la escuadra, RealityKit cierra el agujero Ø10 a 4,6 mm de la base (desde arriba no se ve el fondo de un
  agujero de 12 mm). Para un agujero pasante completo hace falta la pasada con la pieza volteada.

**Pieza de referencia (el usuario no tiene calibre)**: Archivo › «Guardar pieza de referencia para imprimir…» escribe la
escuadra de la validación (70 × 45 × 12 mm, Ø10 pasante, resalte Ø16 × 14) en STL; una vez impresa (con puntos de
rotulador para darle textura) y escaneada, Diagnóstico › Pieza de referencia › «Comparar con el diseño» mide largo, ancho,
grosor, alto, Ø del agujero, Ø del resalte y distancia entre ejes con los rasgos detectados (`ReferencePart`,
`exports/reference_check.json`, también en el contexto del asistente; `scanit reference`). Con la escuadra sintética:
69,87 · 44,94 · 11,99 · 25,94 · Ø9,99 · Ø16,03 · 35,89 → error medio 0,06 mm. El resultado real incluye el error de la
impresora (≈ 0,1–0,2 mm).

**Que la hoja no se vea (petición del usuario)**: el visor abre siempre con la pieza aislada (el interruptor ya no se
recuerda). Se probó reconstruir solo la pieza más una franja de hoja (caja medida en la nube dispersa sobre el papel):
la escuadra salía igual de bien, pero el hub del usuario salía cortado (26,5 × 65 × 91,8 mm en vez de 35,6 × 122,8 × 105:
la nube casi no tiene puntos en el cable), así que la caja sigue siendo el cilindro de la captura guiada. De esa prueba
quedan: la base baja al plano de los códigos cuando el papel no se puede medir (antes se quedaba 0,6 mm alta; escuadra:
grosor 12,07) y el papel se mide lejos del borde deshilachado de la malla.

**Pendiente**: escanear la pieza de referencia impresa (validación real); avisar en el diagnóstico de
agujeros que no llegan a la base (posible pasante sin fotografiar); el modo manual sigue con el recorte de RealityKit
(inflado posible: compensar con cotas).

## Rendimiento del Mac (petición del usuario: «al cambiar de pestañas se siente lag»)

Medido con `sample` (1 ms) sobre una compilación Release, la biblioteca copiada del usuario y el simulador del iPhone
enviando la vista en vivo:

| | Antes | Ahora |
|---|---|---|
| CPU en reposo con Modelo abierto | 45–63 % | 0,2–0,4 % |
| Hilo principal en reposo | 91–99 % ocupado | 0 % |
| Volver a Modelo | relee y reconstruye todo («Cargando malla…») | al instante |
| Trabajo por cambio de pestaña | bloqueado por el redibujado continuo | ~70 ms |

Causas y arreglos:
- **Vista en vivo**: cada fotograma del iPhone (8/s) se decodificaba en el hilo principal y reescribía `model.live`,
  que leen la raíz, la barra lateral y cada fila: la ventana entera se recalculaba 8 veces por segundo. Ahora el
  fotograma va en su propia propiedad, se decodifica fuera del hilo principal y solo si se está mirando la cámara; la
  raíz y las filas leen resúmenes (`liveActive`, `liveCaptureRoot`) que cambian solo cuando hay algo nuevo.
- **Visor 3D**: RealityKit dibuja a 120 Hz en el hilo principal mientras la vista está en la ventana (la preferencia
  de fotogramas de `ARView` no hace nada en macOS; ocultarla tampoco basta). Con la pieza quieta 1,2 s, el visor enseña
  una foto y saca la vista de la ventana; cualquier interacción o cambio la vuelve a poner (sin parpadeo).
- **Animaciones infinitas**: el pulso del icono «En vivo» (y el de «Procesando») obligaba, con Liquid Glass, a repintar
  y esperar al servidor de ventanas en cada fotograma (~30 % del hilo principal). Iconos fijos.
- **Pestaña Modelo**: caché de malla, entidades, capas, pieza aislada y cama de los dos últimos escaneos (antes se leía
  el OBJ tres veces y se construía la textura en el hilo principal cada vez).
- **Exportar**: no repite reparación, rasgos y estimación si no cambió nada.
- Corregido de paso: la cama y la caja no se dibujaban si las capas llegaban antes que la malla.

## Rendimiento del iPhone

- Captura guiada: `shutter` cambiaba en cada fotograma (30/s) y `dome`/`captured` se calculaban a partir de él, así que
  la cúpula y el mapa se redibujaban 30 veces por segundo sin cambiar nada; `trackingProblem` también se asignaba en
  cada fotograma. Ahora el disparador no se observa y lo que ven las vistas se copia solo cuando cambia. Medido en el
  simulador escaneando: el trabajo de SwiftUI en el hilo principal baja a la mitad (5,2 % → 2,6 %).
- Lista de escaneos: los `session.json` (cientos de KB con fotos) se leen fuera del hilo principal, con un indicador
  hasta que llegan (sin el «Aún no hay escaneos» momentáneo).
- Revisado y ya bien: el estado al Mac va como mucho 3 veces por segundo y solo si cambia; las vistas previas se
  codifican fuera del hilo principal; el contorno de Vision 2–3 veces por segundo (menos con el iPhone caliente).

## iPhone: foco que sigue a la pieza y cúpula ajustable (petición del usuario)

- **Foco**: al pulsar «Empezar» se bloqueaba con la exposición y el balance de blancos, así que al acercarse o alejarse
  la pieza salía desenfocada. Ahora solo se bloquean exposición y balance (color constante) y el foco lo lleva la app:
  punto de interés en el centro de la pieza (proyectado con ARKit), enfoque al empezar, al cambiar la distancia un 10 %
  y justo antes de cada foto (espera a que termine, como mucho 0,7 s). Sin probar en el iPhone real (el simulador no
  tiene óptica).
- **Cúpula**: su tamaño sale de la estimación del tamaño de la pieza (1,7 × su radio); si la estimación salía grande
  (poca luz, fondo dentro de la silueta, «Empezar» sin encontrarla) la cúpula era enorme. Se ajusta pellizcando sobre la
  cámara o con − / + («Cúpula · N cm»), y se guarda en la pasada: el Mac aísla la pieza con ese tamaño. Probado en el
  simulador (10 → 6 cm con −, 6 → 26 cm pellizcando; `session.json` actualizado).

## iPhone: captura más cómoda sin perder calidad (petición del usuario)

«Muy sensible al movimiento y a veces exige ángulos incómodos si no puedo rodear la pieza»:
- Anillo bajo a 18° (antes 10°: el teléfono casi a ras de mesa); medio a 38°.
- Radio de cada punto 11° (antes 8,5°; los puntos están a 15°) y 0,15 s de quietud (antes 0,25 s). El límite de
  movimiento sigue saliendo de la exposición (no más foto movida) y cada foto pasa la comprobación de nitidez: una movida
  se repite.
- **No llego**: saltar el punto que pide o todo un lado (±60°, todas las alturas). Lo saltado no se pide (si se pasa
  por él, se fotografía igual) y se guarda en la pasada.
- **Girar la pieza y completar**: con puntos saltados, al acabar se gira la pieza media vuelta sobre la hoja y la nueva
  pasada pide solo lo que faltó, girado 180°, desde el mismo sitio (`rotationDegrees` en la pasada).
- Mac: si la pieza se movió entre pasadas (volteada o girada), vuelve el recorte de RealityKit (hace falta para unir
  las pasadas; desde el cambio anterior estaba apagado en toda captura guiada, también al voltear).
- Probado en el simulador: 18 puntos saltados de un lado, lado accesible completo con 42 fotos, pasada girada con esos
  18 puntos. Sin probar en el iPhone real ni procesado en el Mac con una pieza girada de verdad.


## Contorno y segmentación de la pieza (petición del usuario)

«¿Podemos mejorar la detección de contorno y la segmentación?»
- **Diagnóstico**: con la pieza sobre la hoja de calibración, Vision (primer plano genérico) devolvía hoja y pieza como
  una sola instancia: el contorno en vivo del iPhone y las máscaras de cada foto recortaban **la hoja entera** (todas
  las fotos del hub). Sin hoja (el aerosol) ya iban bien.
- **`PartSegmenter`** (ScanCore): Vision sobre un recorte alrededor de donde está la pieza; la hoja se sale del recorte
  y queda como fondo. Descarta lo que se comporta como apoyo (contiene ≥ 2 códigos de la hoja o, en un recorte, ocupa
  tres lados o casi todo), se queda con lo que cae en la región esperada (o bajo el punto de enfoque y lo que lo toca) y,
  si la pieza se sale por un lado interior (un cable), agranda el recorte una vez. `ShotCamera` proyecta el cilindro
  de la pieza con la pose de ARKit de cada foto (convención comprobada con los códigos del hub: 5–41 px de error de
  reproyección en fotos de 4032 px, frente a cientos con la otra).
- **iPhone**: el contorno en vivo mira alrededor del cilindro de la pieza ya fijada o de la última silueta; mientras se
  apunta, los códigos de la hoja leídos hace < 1,5 s marcan el fondo. Las máscaras de cada foto usan el cilindro de la
  pasada y los códigos que se lean en la foto, y se guardan como `masks/NNNN_part.tif`.
- **Mac**: `PartMasks` (y `scanit masks`) recalcula las máscaras de la pieza: alrededor de la pieza reconstruida si
  la hay, si no del cilindro del iPhone. El proceso automático lo hace solo antes de reconstruir en capturas guiadas o
  sobre la hoja que no tengan máscaras `_part` (las antiguas no se borran). Fotos › «Aislar la pieza» lo hace a mano.
  Al pasarlas a RealityKit se agrandan un 0,5 % del lado (que no se coma un cable).
- **Medido**: hub del usuario (copia): 43/43 fotos con la pieza y el cable aislados en 3 s (con la malla; 39/43 solo
  con el cilindro del iPhone). Reconstruido con ellas: 43/43 alineadas, 35,6 × 123,2 × 104,5 mm (antes
  35,6 × 123,8 × 104,5), estanca, base algo más limpia y **134 s frente a 168 s**. Escuadra sintética con máscaras
  exactas: misma precisión (±0,02 mm) y STL de 70,4 × 45,4 mm (nominal 70 × 45). Se corrigió que el proceso decidiera
  si usar máscaras antes de recalcularlas.
- **Pendiente**: a veces queda un trozo suelto de hoja pegado a la base (pasa también sin máscaras: 81,8 mm de largo
  de placa en una escuadra sintética); se puede quitar con las máscaras y las poses (lo que se proyecta fuera de la
  pieza en la mayoría de las fotos). El contorno en vivo con Vision no se puede probar en el simulador (usa la escena):
  sin probar en el iPhone real.

## Restos de hoja pegados a la base (petición del usuario)

- **Qué pasaba**: a veces RealityKit deja un trozo de hoja levantado junto al pie de la pieza, más alto que una solapa
  (la limpieza de solapas solo quita lo que queda a ≤ 1,5 mm del corte), y acaba en el STL: escuadra sintética de
  70 × 45 mm medida 81,8 × 56,3, con o sin máscaras.
- **`SilhouetteCarve`**: con las máscaras de la pieza (`_part.tif`, 640 px, margen 0,4 %) y las poses de RealityKit
  se cuenta, por vértice, en cuántas fotos se ve y en cuántas cae fuera de la silueta; fuera en ≥ 60 % (y visto en
  ≥ 4 fotos) es resto. Se guarda en `exports/silhouette.json` (ligado a la malla por número de vértices y triángulos) y
  lo aplica `MeshCrop.removeSkirt`: los restos no cuentan para la huella de la pieza, se quitan si quedan fuera de ella
  y solo hasta 8 mm sobre el corte, y su borde baja al plano para que la tapa cierre la base.
- **Por qué esos límites** (medido):
  - Quitando a cualquier altura, en el hub se comía el cable (552 vértices a 78–88 mm: Vision no siempre recoge el
    cable entero y cae fuera en la mitad de las fotos). Con la franja de 8 mm, en el hub solo toca 2 vértices: misma
    malla, cerrada, 123 mm con el cable.
  - Quitando también lo que queda dentro de la huella, la base quedaba abierta y la pieza perdía 1,8 mm de alto.
  - Con un margen de silueta de 1,2 % sobrevivían restos a ~4 mm de la pieza.
- **Resultado** (escuadra sintética, nominal 70 × 45 mm, Ø y grosor sin cambios, siempre cerrada):
  sin máscaras 81,8 × 56,3 → 70,8 × 45,8; máscaras de Vision 82,3 × 59,6 → 72,3 × 47,6; proceso automático completo
  77,0 × 51,2 → 72,9 × 47,3; con máscaras exactas o de la hoja, sin cambios (70,4 × 45,4 y 70,6 × 45,4). En la
  verdad sintética, ninguno de los vértices quitados era de la pieza.
- Se calcula en el paso «Aislando la pieza» del proceso automático y al pulsar «Aislar la pieza» (que además rehace el
  STL al momento). Solo con la hoja de calibración (hace falta su plano y los mm por unidad).
- **Pendiente**: queda a veces una aleta fina en la tapa (+1…3 mm en una esquina); sin hoja (solo la mesa de ARKit) no
  se aplica.

## Revisión de las dos capturas del aerosol (petición del usuario)

Capturas de las 11:31 (versión anterior) y 11:42 (ya con la segmentación nueva) del mismo aerosol, sin hoja.
- **11:42 salió cortada (127,8 mm, base abierta)**: el iPhone no localizó la pieza al pulsar «Empezar» (radio 5 cm y
  alto 10 cm por defecto, sin mesa: «supuesta a 30 cm») y el Mac acotó RealityKit a ese cilindro: la malla misma solo
  tenía 139 mm. Las máscaras de la pieza de las 60 fotos estaban bien.
  - Con máscaras de la pieza en ≥ 80 % de las fotos, o sin mesa medida, ya no se acota la reconstrucción al cilindro del
    iPhone (`AutoPipeline.shouldBoundReconstruction`): las máscaras ya aíslan la pieza.
  - El recorte se agranda hasta donde llega la pieza según las fotos (vértices dentro de la silueta en ≥ 75 % de las
    vistas, `SilhouetteCarve.partBounds`), y sin mesa ni hoja la base se corta en su punto más bajo y se tapa.
  - Resultado: 55,2 × 54,1 × 193,9 mm, cerrada.
- **11:31 perdió 11 mm de pie**: la mesa de ARKit quedó ~11 mm alta y el corte se comió la base. Si las fotos ven pieza
  por debajo de la mesa de ARKit (≥ 2 % de los vértices, y a ≤ 25 mm: más abajo podría ser un reflejo), el corte baja a
  su punto más bajo. Con la hoja no cambia nada (su plano es preciso). Resultado: 190,7 mm; las dos capturas cuadran
  ahora con la diferencia de escala de ARKit entre ellas (1,6 %, la misma que en el diámetro).
- **Escala sin hoja**: ARKit da Ø 53,1 y 53,9 mm en las dos (lata estándar de 53 mm): ±1,5 % es lo esperable; para cotas
  precisas, la hoja o una cota de calibre.

## Abolladuras de piezas de revolución (petición del usuario)

`RevolutionFit` (ScanCore) y `PrintPrep.revolution` (auto / sí / no, en «Precisión de la pieza»):
- Eje entre X, Y, Z y el principal; rodajas de 1 mm; radio de cada rodaja con una recta radio–altura (los hombros y
  conos no cuentan como falta de redondez). Una rodaja es circular si ≥ 50 % de sus puntos está en el círculo (± 3,5 % o
  0,35 mm) y ≤ 12 % sobresale: las abolladuras se hunden; las esquinas de un hexágono, un cuadrado o un óvalo sobresalen
  y no se tocan.
- Corrección hasta 8 mm (30 % del radio) hacia dentro y 1,5 mm hacia fuera (3 mm forzado): un saliente de verdad no se
  aplana. Lo que se pasa del límite en una zona circular sigue a sus vecinos (sin cráteres); un pico suelto también.
  La aleta de 1 mm que deja la tapa de la base en los 2 mm de abajo va al radio del perfil.
- En automático solo si ≥ 60 % de la altura es circular. Aerosoles: 73–86 % circular, corrección media 0,2–0,4 mm,
  Ø mediano 53,1/53,9 mm; el hub y la escuadra no se tocan (0–4 %). Tests: lata abollada redonda otra vez (< 0,15 mm),
  cono con escalón conservado, hexágono y caja intactos.
- `scanit revolve <sesión> [--force]`.
- Pendiente: si más de la mitad de una sección está hundida (el hombro de la captura de las 11:31) no se corrige (el
  radio verdadero es ambiguo), y un bulto de 2 mm en la de las 11:42 se respeta como posible saliente.

## Asistente: repara él mismo (petición del usuario)

Herramientas nuevas (`AssistantEdits.swift`), con permiso «Permitir que repare la pieza» (por defecto sí):
- `inspect_print_mesh` (la pieza tal como se imprimiría, con imagen sombreada opcional), `apply_print_fix` (reparar,
  superficie, cotas, enderezar, revolución), `clean_remnants` (máscaras de la pieza + restos de hoja + recorte a la
  pieza), `set_crop`, `undo_edit`, `list_edits`.
- Solo cambian la preparación para imprimir, el recorte y la limpieza de restos, nunca la reconstrucción. Cada cambio
  queda en `exports/assistant_edits.json` con antes/después; la pestaña Asistente lo enseña con «Deshacer», y la app
  rehace el STL y el visor al terminar cada turno. Volver a procesar, excluir fotos o cambiar la escala siguen siendo
  propuestas con botón. Hasta 20 llamadas a herramientas por turno (antes 12).
- El prompt le pide el método: mirar → un cambio justificado → comprobar → deshacer si empeora.
- Test con proveedor simulado: aplicar, deshacer y sin permiso no cambia nada. Sin probar con un modelo real (sin
  llamadas de pago).

## Cúpula y aviso de fotos

- La cúpula se dibujaba con el radio horizontal de la pieza: en una pieza alta (aerosol de 24 cm) quedaba más pequeña
  que ella y flotaba en su mitad de arriba. Ahora envuelve la pieza entera (esfera que la contiene).
- El diagnóstico avisaba «pocas fotos (57); se recomiendan 150–200» tras una cúpula completa de 60: con la cúpula
  completa solo avisa si quedan menos de 40 tras descartar las movidas.
- La cúpula de 60 puntos funcionó bien en las dos capturas (57–58 alineadas de 58–60; 92–100 % de cobertura sin contar
  la base). Lo que falló fue localizar la pieza al empezar; ahora el Mac ya no depende de eso.

## «No veo diferencias en el primero» (tras volver a procesar)

- Los dos se procesaron bien (11:31: 54,6 × 54,3 × 190,7 mm; 11:42: 55,1 × 54,6 × 193,9 mm; revolución aplicada en el
  71 y el 87 % de la altura), pero el visor enseñaba en «Pieza aislada» la malla recortada SIN preparar: reparar,
  abolladuras, enderezado, cotas y cambios del asistente solo se veían en el STL. Ahora la capa enseña la pieza tal como
  se imprime (`ViewerLayers.printedMesh`: `PrintPart.prepare` sin apoyar en la cama y devuelta al sistema del modelo) y
  se rehace al cambiar la preparación. Comprobado en una copia: 11:42 sale como un cilindro limpio; en 11:31 queda la
  abolladura del hombro (más de media vuelta hundida, ver arriba).
- El STL de 11:42 tenía «4 huecos, 5 aristas con tres caras, paredes de 0,01 mm»: lo causaba aplastar contra la pared la
  aleta de 1 mm que deja la tapa de la base (juntaba sus caras). Desactivado (`clampBaseFin`, `scanit revolve --fin`):
  ahora «Lista para imprimir»; la aleta queda como aviso de pared fina.

## Procesar con o sin IA (petición del usuario)

- «Mejorar con IA al terminar» (Inspector › Proceso, apagado por defecto): al acabar el proceso automático, el
  asistente recibe el encargo de dejar la pieza lo mejor posible para imprimir (`AssistantSession.Goal.improve`): mira la
  pieza tal como se imprimiría, aplica uno a uno los arreglos que justifiquen los datos, comprueba cada uno y deshace lo
  que empeore; lo que necesita volver a procesar o fotografiar queda como propuesta o en el plan. Lleva implícito el
  permiso de cambiar la pieza. Al terminar, la app rehace el STL y el visor.
- «Mejorar ahora» hace lo mismo con una pieza ya procesada. Usa el proveedor, el modelo y la clave de Asistente; cada
  pieza es una llamada de pago. Sin IA, el proceso es el determinista de siempre.
- Test con proveedor simulado (encargo de mejora en el primer mensaje, cambio aplicado y guardado). Sin probar con un
  modelo real.

## Textura igual de corregida que la pieza aislada (petición del usuario)

«La pieza aislada es mucho más lisa que la vista con textura»: son dos mallas. La aislada es la que se imprime
(preparada: reparada, abolladuras corregidas…) y no tiene textura (no le hace falta a la impresora); la de textura era la
reconstrucción tal cual.
- Con «Pieza aislada» + «Textura», el visor enseña ahora el OBJ con textura recortado como la pieza y con la MISMA
  corrección de revolución (`RevolutionFit.apply(_:fit:)` con el ajuste de la malla recortada,
  `ViewerLayers.printedTexturedOBJ`). Con «Forma», la malla que se imprime. Apagada, la reconstrucción tal como salió de
  las fotos (para juzgar la captura).
- El recorte con textura (`MeshCrop.applyTextured`) quita también las solapas y los restos de hoja o mesa del pie, como
  la malla que se imprime (sin mover vértices: la textura no se deforma). Arreglado de paso el emparejamiento de
  triángulos tras filtrar.
- Comprobado en copias de las dos capturas del aerosol: la lata sale recta, con su etiqueta, sin abolladuras y casi sin
  flecos en el pie.

## Claude Code repara las piezas (petición del usuario)

- `scanit mcp [carpeta-de-sesiones]`: servidor MCP por stdio (JSON-RPC 2.0, un mensaje por línea; por defecto la
  biblioteca de ReconStudio) con las herramientas del asistente: `list_sessions`, diagnóstico (`get_diagnostics`,
  `get_session_context`, `render_view`, `list_photos`, `get_photos`, `measure_features`, `check_known_dimensions`) y
  reparación (`inspect_print_mesh`, `apply_print_fix`, `clean_remnants`, `set_crop`, `undo_edit`, `list_edits`). Cada
  una lleva `session` (id, su comienzo, nombre o "latest"). Tras cada cambio rehace el STL y la comprobación para
  imprimir. Las instrucciones del servidor resumen el método (mirar → un cambio → comprobar → deshacer si empeora).
- Así Claude Code trabaja con la suscripción del usuario, sin clave de API. Se conecta con
  `claude mcp add scanit --scope user -- <repo>/Packages/ReconKit/.build/release/scanit mcp`.
- Probado con un cliente MCP de prueba sobre una copia de la biblioteca: initialize, tools/list (14), list_sessions,
  inspect_print_mesh con imagen, apply_print_fix con STL rehecho, list_edits, undo_edit y errores.
- Pendiente: sin la aleta de la base aplanada (ver arriba), el STL de 11:31 mide 57,4 mm de ancho en vez de 54,3 (la
  aleta de 1 mm cuenta en la caja); hay que rehacer el pie de las piezas de revolución en vez de aplastarlo.

## Que la IA deje la pieza perfecta midiendo, no solo mirando (petición del usuario)

- **`SurfaceDefects.find`** (ScanCore): bultos, hoyos y huecos con centro, tamaño y altura/profundidad en mm, y si están
  en una cara plana. Referencia: en cada vértice, una cuadrática ajustada de forma robusta (Tukey) al ANILLO de vecinos
  entre 0,45 y 1 radio con normal parecida, extrapolada al centro; solo cuenta si el anillo rodea el vértice (9 de 12
  sectores) y la desviación es creíble (≤ radio/3). Se probó antes con suavizado de Taubin (no ve defectos de unos mm:
  es un paso bajo que los conserva) y con la cuadrática sobre el disco entero (se dobla hacia el hoyo). La tapa de la
  base no cuenta. Lámina de prueba: hoyo de 0,9 mm medido 0,75; bulto de 0,7 medido 0,66.
- **`ShapeConformance`**: cada cara plana P* y agujero/resalte C* con su desviación de la forma ideal (RMS, cuánto
  sobresale y se hunde, dónde) y, en piezas de revolución, las secciones menos redondas.
- **`MeshEdit`** en `PrintPrep.meshEdits` (sistema del STL, en orden; se aplican al final de `prepare` y el visor
  deshace el apoyo con `Prepared.bedShift`): `smooth` (proyecta la zona a la superficie de sus vecinos), `flatten`
  (contra la cara que la rodea o un plano exacto, solo lo que está en esa cara: no aplana otra cara paralela),
  `cylinder` (radio exacto), `round` (abolladura grande de pieza de revolución → radio sano de cada sección + suavizado)
  y `fill_holes`. También se ven en la pieza aislada con textura.
- **Herramientas del asistente (y de `scanit mcp`)**: `find_defects` (con `scale_mm` y mapa de color de la
  desviación), `render_region` (primer plano de una zona, forma o desviación), `edit_mesh` y `perfect_shape` (una
  forma detectada exacta, con el diámetro de una cota si se sabe), con antes/después en mm. `undo_edit` de un cambio
  intermedio deshace antes los posteriores (antes los borraba sin marcarlos). Hasta 40 herramientas por turno.
- **Probado** con un cliente MCP en copias: escuadra sintética sin defectos locales y sus formas a 0,07–0,14 mm RMS;
  agujero C2 a Ø10 exacto (RMS 0,13 → 0) y Ø 10,00 al volver a medir; cara P2 0,105 → 0,050 mm RMS sin tocar la tapa
  del resalte (en la primera versión la aplanaba: corregido con test); aerosol: par bulto/hoyo 0,72 → 0,18 mm, hombro
  abollado de las 11:31 rellenado con `round`. Hub: defectos de 0,3–1,2 mm.
- **Pendiente**: en la tapa y el hombro del aerosol (curvatura fuerte, pulsador) salen bultos de 1–2 mm que son forma
  real: hay que mirarlos antes de tocarlos (la IA lo tiene en las instrucciones).

## Claude en vivo, retoques que sobreviven a reprocesar y fidelidad a las fotos (petición del usuario)

- **Retoques que se reajustan**: `perfect_shape` guarda la intención («esta cara es plana», «este agujero es Ø8») con
  `MeshEdit.refit` (y `fixedRadius` si el diámetro es una cota); al aplicarse vuelve a medir el plano (mediana de la
  distancia de los vértices cercanos que miran igual) o el eje del cilindro (círculo por mínimos cuadrados) en la malla
  de ese momento. Volver a procesar (malla medio milímetro distinta) ya no impone la posición antigua. Cada retoque
  guarda la reconstrucción sobre la que se hizo y la preparación avisa si es otra. Test con la pieza movida 0,6 mm.
- **En vivo en ReconStudio**: la app mira cada 1,5 s la sesión en pantalla (y cada 6 s las demás) — manifiesto, lista
  de cambios del asistente y STL — y, si otro programa la cambió, pone al día el visor, la comprobación para imprimir y
  la lista, con un aviso «Claude aplicó E2 «…» · tamaño». Lo que hace la propia app no cuenta (se apunta al hacerlo).
  `scanit mcp` rehace el STL como el proceso automático (deja al día `auto.json`) y rehace su diagnóstico si la
  reconstrucción cambió. Probado con la copia de pruebas: el aviso y el visor cambian solos.
- **Fidelidad a la pieza real** (`PartFidelity`): la pieza que se imprime proyectada en cada foto con su pose, contra la
  máscara de la pieza: solape (IoU), banda que sobra y que falta (media a lo largo del contorno y percentil 95, en mm a
  la distancia de la pieza), zonas F* de la malla que se salen de la silueta real en muchas fotos, y fotos atípicas
  marcadas como «¿máscara mala?». En paralelo por foto (~5 s con 58 fotos). Primer intento: la silueta salía llena de
  agujeros (caras de delante y de detrás se anulaban al rellenar): todos los triángulos en el mismo sentido, con test.
  Aerosol de las 11:42: IoU 0,965, sobra 0,28 mm y falta 0,44 mm en la foto típica (1 px ≈ 0,38 mm); la foto 15 sale
  como máscara mala (se comió un cable). En las 11:31, lo que falta se concentra en el hombro (z 145–167 mm): la
  abolladura que vio el usuario.
- **Herramientas nuevas** (asistente y MCP): `get_part_photos` (cutout: la pieza recortada a más resolución; outline;
  compare: contorno real y silueta de la malla), `compare_with_photos`, `view_part` (pieza que se imprime o
  reconstrucción, cualquier ángulo, modos thickness y fidelity nuevos, marcas de huecos, paredes finas, defectos y
  zonas F*), `inspect_topology` (aristas de borde y no-manifold, huecos, componentes, agujeros pasantes, volumen,
  paredes finas T* con mapa de espesor por vértice) y `add_known_dimension` (rechaza un rasgo que mida >15 % distinto:
  con «ajustar a mis cotas» reescalaría la pieza entera; se deshace con `undo_edit`).
- **Volver a procesar desde Claude Code**: `request_processing` deja `exports/processing_request.json`; ReconStudio la
  atiende (excluye las fotos, pone el detalle y la mete en su cola) si está activado «Permitir que repare la pieza», y si
  no avisa con un botón «Procesar». `processing_status` dice si se aceptó, si sigue y si ya hay reconstrucción nueva.
  Probado de punta a punta con la copia de pruebas.
- **Pendiente**: la base de las piezas de revolución sigue con una aleta fina (T1–T5 de 0,13–0,57 mm en el aerosol):
  reconstruir el pie en vez de dejarlo así.

## Cotas reales del aerosol y precisión de la escala (petición del usuario)

- El usuario dio las medidas de internet del aerosol: Ø 53 mm (medida estándar de bote) y ~201 mm de alto con la tapa.
- Cuerpo medido (cilindro C1): 53,25 mm (11:31) y 53,92 mm (11:42): +0,5 % y +1,7 %, dentro del ±1,5 % de la escala
  de ARKit (iPhone 15 Plus sin LiDAR ni hoja). Altura: 190,8 y 193,9 mm. Las dos capturas dan la misma proporción
  alto/diámetro (3,60), que la escala no cambia: o la altura de internet es de otra versión del bote o ambas pierden
  ~10 mm; la comparación con las fotos solo ve ~2 mm de falta en la base. Pendiente: medirla con una regla.
- **Cambio**: `PrintPart.prepare` ajustaba las cotas suponiendo una escala de ±0,3 % (hoja/LiDAR); ahora usa la
  precisión real de la escala de la sesión (`ScalePrecision`, ±1,5 % con ARKit). Con la cota Ø 53 en C1, las dos
  capturas pasan a 190,1 y 191,2 mm de alto (antes 190,8 y 193,9: diferencia 3,1 → 1,1 mm) y el cuerpo a 52,96 y 53,17.
- Cota Ø 53 ± 0,5 guardada en las dos sesiones reales con `add_known_dimension` (E30 y E1, se deshacen en «Cambios del
  asistente»). La altura no se guardó: contradice a las dos capturas.

## Captura sin rodear la pieza, distancia según el tamaño y luz medida en la pieza (petición del usuario)

El usuario: la cúpula es mejor que el modo manual, pero en un escritorio o una mesa contra la pared no se puede dar la
vuelta; que se adapte a piezas grandes, medianas y pequeñas y que el foco se ajuste a la pieza.

- **Alcance antes de empezar** (iPhone, «¿Puedes rodear la pieza?»): vuelta entera, media vuelta o solo de frente.
  Con media vuelta / de frente, cada pasada pide solo los puntos de la cúpula que caen en el arco que se tiene delante
  (el giro + 30° de solape, centrado donde está quien fotografía al empezar) y al acabar la tarjeta «Giro 1 de 3 listo ·
  Ya la he girado» pide girar la pieza en el sitio hacia la derecha (180° o 120°). `CaptureDome.reachable` usa los ids
  de la cúpula entera (de la pieza), así que se sabe qué falta de la pieza y nada se repite; en el simulador, tres giros
  de frente = 25 + 20 + 15 = 60 puntos distintos.
- **Giro medido con la hoja**: si la pieza está sobre la hoja y se gira la hoja con ella, el iPhone mide el giro real con
  los marcadores (`SheetPlacement.turnDegrees`, test con el signo del rumbo) en vez de suponer el nominal, y la hoja sigue
  valiendo para la escala. Si la pieza giró sobre la hoja quieta, la pasada lo apunta (`sheetTurned = false`) y
  `MarkerFusion.eligibleShots` ya no mete esas fotos en la escala de la hoja (antes entraban: en el modelo la hoja salía
  en dos sitios). Lo mismo para el «Girar la pieza y completar» de los puntos saltados, que ahora conserva los ids de
  la cúpula (antes se renumeraban y los visores pintaban cada foto en otro punto).
- **Interrupciones** a mitad de los giros: el arco se vuelve a situar en el mundo nuevo de ARKit sin contar un giro que
  no se hizo.
- **Distancia según la pieza** (`CaptureFraming`): pequeña / mediana / grande por la esfera que la envuelve; distancia
  para que llene ~60 % del lado corto de la foto y nunca más cerca que la distancia mínima de enfoque del iPhone
  (`minimumFocusDistance` × 1,1). La primera foto se pide a esa distancia (0,75–1,4×) y después, como antes, parecida a
  la primera; más cerca de lo que enfoca → «Aléjate: tan cerca no enfoca». El mensaje al fijar la pieza dice tamaño y
  distancia («Pieza mediana: unos 10 × 8 cm; fotografíala a unos 25 cm»). Pieza pequeña que ocupa poco a la distancia
  mínima de enfoque → recomienda el modo manual a 48 MP.
- **Exposición sobre la pieza**: al bloquear la óptica la primera vez se mide la exposición en el centro de la pieza
  (`exposurePointOfInterest`) y se espera a que se asiente; en los giros siguientes no se vuelve a medir (mismo color en
  todas las fotos). El enfoque ya iba a la pieza antes de cada foto.
- **Mac**: la escala de ARKit y la alineación por pasada ya admitían que la pieza se moviera entre pasadas; test nuevo
  con tres giros solo por delante (factor con error < 0,5 %, tres alineaciones con residuo < 6 mm). El visor pinta cada
  pasada girada con sus puntos y su giro.
- **Sin probar en un iPhone real**: el giro medido con la hoja (el simulador no gira la pieza), la exposición sobre la
  pieza y la distancia mínima de enfoque real; la reconstrucción de una captura real hecha girando la pieza.

## Todas las vistas del visor enseñan la misma pieza (petición del usuario: «revísalo a profundidad»)

Discrepancias encontradas en el visor del Mac (las mismas de antes, más de las que se veían):
1. «Pieza aislada» con **Textura** no era la pieza que se imprime: solo llevaba la corrección de revolución y los
   retoques locales; le faltaban el ajuste a las cotas (−1,7 % de escala en el aerosol de las 11:42), las caras
   enderezadas, la compensación de superficie y la reparación. Forma y textura de tamaño y forma distintos.
2. **Cobertura** ignoraba «Pieza aislada» y enseñaba la malla entera, con mesa.
3. **Caja y medidas** y la **cama** salían de la malla recortada sin preparar: la caja no medía lo mismo que el STL (hasta
   2,6 mm en el aerosol) y la cama quedaba en el plano de la mesa, no donde se apoya la pieza.
4. Las marcas de **paredes finas** salían desplazadas en altura lo que se bajó la pieza para apoyarla.
5. La pieza aislada salía azulada y la reconstrucción gris; con «Forma», las costuras de la textura salían como líneas
   de sombra (normales partidas por vértice de render).

Cambios:
- `ViewerLayers.printedViews`: UNA preparación para todo (forma, textura, fondo gris, cama y caja). La textura es el OBJ
  recortado con cada vértice llevado al punto más cercano de la malla que se imprime (`ClosestPointGrid`, nuevo, test
  contra fuerza bruta), tras deshacer el cambio de escala de las cotas alrededor del centro de la base para que no
  resbale; los triángulos que la preparación quitó (a > 3 mm o 2 % del tamaño) se quitan, y debajo va la pieza que se
  imprime en gris 0,12 mm hacia dentro, que rellena lo que no sale en ninguna foto (tapa de la base, huecos cerrados).
- Cobertura de la pieza aislada (`printedCoverage`) con las cámaras en el mismo marco que la preparación.
- Cama en la base de la pieza; caja de la pieza que se imprime; paredes finas con el apoyo deshecho; mismo gris en todas
  las vistas sin textura; normales por vértice de la malla (sin líneas en las costuras).
- Sin «Pieza aislada», un aviso «Reconstrucción sin preparar» (lo que se imprime es lo de la pieza aislada).
- `scanit views <sesión>` compara las vistas. Aerosol 11:31: forma = caja = STL 56,96 × 55,16 × 190,09 mm, textura
  56,85 × 54,98 × 190,09 (4,2 % de la pieza sin foto, en gris); 11:42: forma = caja = STL 59,96 × 56,61 × 191,22, textura
  59,30 × 56,25 × 191,22 (0,5 % en gris). Antes la caja medía 57,31 × 55,36 × 190,77 y 60,79 × 57,63 × 193,87.
  Comprobado en la app de pruebas: Forma, Textura y Cobertura con la misma silueta y la misma caja.

## Mejoras para iPhones sin LiDAR: envolvente visual y profundidad estéreo (petición del usuario)

### Envolvente visual (`SilhouetteFit`, «Ajustar a las siluetas», activado de serie)
- Con la máscara de la pieza en cada foto y su pose: para cada vértice, cuánto puede moverse por su normal antes de
  salirse de la silueta en cada foto que lo ve de canto (distancia con signo al borde de la máscara ÷ píxeles por mm a
  lo largo de la normal). Mete lo que se sale de la silueta en la mayoría de esas fotos (hasta 2 mm) y rellena las
  depresiones lisas rodeadas de superficie que sí toca la silueta (hasta 4 mm, hondo/ancho ≤ 0,25, sin aristas vivas
  con normales suavizadas, no en la base ni en caras que miran a la mesa). Va antes de la corrección de revolución.
- Lo que hubo que corregir midiendo (aerosol 11:31 y 11:42, «hub» real y escuadra sintética, `scanit hull`):
  1. Abolladuras rechazadas por «aristas vivas» que eran ruido de la malla → aristas con normales suavizadas y solo si
     son un borde entero (> 8 % de la zona).
  2. Fotos que ven la superficie casi de frente inflaban las distancias → solo fotos que la ven casi de canto (> 72°);
     con 60°, el techo de la escuadra sintética (perfecta) subía 1,3 mm (el borde de detrás tapa una cara horizontal).
  3. Normales con la orientación girada: rellenar hundía → el sentido se decide con las siluetas (cómo cambia la
     distancia al borde al avanzar), no con el de los triángulos.
  4. Meter con la 3.ª foto más estricta se comía pieza donde una máscara recorta de más → mediana de las fotos de canto.
  5. Escalones al meter 2–4 mm en el «hub» → desplazamiento suavizado en 6 pasadas.
- Resultado (con revolución, como en la app): falta frente a las fotos 11:31 0,455 → 0,309 mm, IoU 0,967 → 0,970, peor
  defecto pequeño 2,03 → 1,69 mm; 11:42 1,006 → 0,979 mm, 2,26 → 1,93; hub 0,719 → 0,662 mm; escuadra sintética igual.
  Test con un cilindro sintético: abolladura lisa rellenada, muesca estrecha y tapa sin tocar.
- En el inspector («Precisión de la pieza»), en el resumen de la preparación, en las notas que lee el asistente y en
  `apply_print_fix silhouette`.

### Profundidad estéreo (cámara doble, modo manual)
- iPhone sin LiDAR: botón «Estéreo» en el modo manual: `builtInDualWideCamera` con entrega de profundidad (misma
  prueba de tamaños y alternancia que con el LiDAR), pasando a la cámara principal (1×). Cada foto guarda si la cámara
  dio la profundidad como `absolute` o `relative`; la sesión, `depthSource = stereo`.
- Mac: no entra en la escala ni en RealityKit (`hasDepth` es solo LiDAR). En el paso de escala se calcula
  `stereoScale` con las tomas métricas y se anota cuánto difiere de la escala vigente (registro del proceso y contexto
  del asistente). Si la cámara da profundidad relativa, se dice que no sirve para la escala.
- **Sin probar en un iPhone real**: si la cámara doble da profundidad a 1× en tu iPhone 15 Plus, si la da como
  absoluta y cuánto acierta a 20–40 cm. Prueba propuesta: una captura manual con «Estéreo» y la hoja debajo.

### Profundidad por IA desde una foto («LiDAR virtual»): probada y NO integrada
- Modelo: Depth Anything V2 Small F16 de Apple (Core ML, Apache 2.0, 49,8 MB, descargado de ml-assets.apple.com con
  permiso del usuario; entrada 518 × 392, salida de profundidad relativa). Depth Pro 2 (métrico) se descartó por su
  licencia de solo investigación y su error publicado (AbsRel ≈ 0,13 en objetos de mesa).
- `AIDepth` + `scanit aidepth <sesión> --model <mlmodelc>`: en cada foto con máscara, la pieza recortada pasa por la IA;
  su salida se ajusta como profundidad inversa a la malla (a·(1/d) + b, mínimos cuadrados con descarte) y por vértice se
  saca cuánto más lejos está la malla que lo que ve la IA (mediana de las fotos que lo ven de frente). Se compara con lo
  que corrige la revolución, que en una lata es la abolladura real.
- Resultado: la IA sigue la forma (correlación por foto 0,93 en las 11:31 y 0,98 en las 11:42) y señala las abolladuras
  con el signo bueno, pero las exagera (3,3 y 3,0 mm donde la revolución corrige 1,7 y 1,3) y en zonas sanas tiene un
  ruido de ±2 mm (p10–p90); por vértice, correlación 0,32 y 0,22 con la revolución. Corregir la malla con ella metería
  más ruido que el que quita: no entra en la preparación. El comando queda para repetir la prueba con otros modelos.

## Puntos de chequeo de la escala de la hoja (de la investigación de fotogrametría del usuario)

- La investigación pide trazabilidad: medir el error de escala con puntos que no se usaron para calcularla (no con el
  error de reproyección). `MarkerScaleEstimator` ya ajusta la hoja como cuerpo rígido junto con la focal; ahora, además,
  para cada par de marcadores opuestos ((0,4), (2,6), (1,5), (3,7): 210–262 mm) recalcula escala, plano y focal SIN ellos
  y mide la distancia entre los dos frente a la real (`MarkerScaleEstimate.checks`: error por par, RMS, máximo, y lo lejos
  que quedan de su sitio en la hoja).
- `ScalePrecision` usa el error comprobado si es peor que el supuesto (±0,2 % con la hoja medida); se ve en Escala
  («Comprobada»), en el registro del proceso, en el contexto del asistente y en `scanit markers`.
- Sintético: hoja buena ≤ 0,004 % y 0,02 mm; esquina levantada 4 mm → el marcador apartado sale a 4,0 mm de su sitio;
  hoja sin medir impresa al 98,5 × 99,2 % → pares a +0,36 % y −0,56 % (lo supuesto era ±0,24 %).
- Real («hub», con la hoja): escala de la hoja ±0,11 %, comprobada +0,087 / −0,004 / +0,068 / −0,104 % (RMS ≈ 0,08 %),
  marcadores apartados a 0,48 mm RMS. En esa captura la escala de ARKit difería un 9,6 %. Las dos capturas del aerosol
  no tienen la hoja en ninguna foto (se hicieron sin ella): su escala es la de ARKit.
- Siguientes, de la misma investigación: esquinas de los QR además del centro (cuatro veces más puntos para fijar focal y
  escala), un margen de distancia más estrecho en la captura (la focal cambia con el enfoque) y una pieza de referencia
  para validar contra una medida física.

## Esquinas de los QR en la escala de la hoja (de la investigación de fotogrametría del usuario)

- El detector ya guardaba las cuatro esquinas de cada QR, pero el ajuste de la hoja solo usaba el centro. Comprobado con
  la hoja renderizada y girada 0°, 90°, 180° y 37°: Vision nombra las esquinas por los patrones del propio código (no
  por cómo salen en la foto), así que cada una corresponde siempre al mismo punto de la hoja; sin sesgo (±0,02 mm de
  media) y con 0,2–0,4 mm de ruido (el centro, cruce de las diagonales, es más fino).
- `CalibrationSheetInfo.corners` (con la corrección de la hoja medida) y `MarkerObservation.corners`; el ajuste conjunto
  de la hoja (pose, escala y focal) añade las cuatro esquinas de cada avistamiento con peso 0,5 (`Options.cornerWeight`).
  También en los puntos de chequeo. `scanit markers --corner-weight W` para comparar.
- Sintético con la focal desconocida (iPhone sin LiDAR) y esquinas con el ruido de Vision, 8 repeticiones: error de
  escala 0,073 % → 0,034 % RMS, focal 0,082 % → 0,040 %. «Hub» real (focal conocida, con LiDAR): casi igual, como era de
  esperar (comprobada ≈ 0,077 → 0,072 % RMS, marcadores apartados a 0,48 → 0,45 mm).

## Distancia de captura más estrecha por el «focus breathing» (de la investigación de fotogrametría del usuario)

- Medido en las dos capturas del aerosol (focal de ARKit de cada foto frente a su distancia a la pieza): 11:31, fotos a
  199–443 mm, focal 0,7654–0,7873 del lado largo (2,9 %), correlación −0,96, −1,2 % cada 10 cm; 11:42, 242–426 mm, 3,1 %,
  −0,9 % cada 10 cm. Al reenfocar a distancias distintas la lente cambia de focal: quince veces la precisión de la hoja.
  La escala por la hoja ya usa la focal de cada foto guiada, pero RealityKit no la recibe.
- `GuidedShutter.Configuration.distanceRange` pasa de 0,6–1,7 a 0,8–1,25 veces la primera foto (máx/mín 2,2× → 1,56×;
  focal ~1,2–1,6 %), y la distancia de la primera foto de la sesión manda en todas las pasadas (girar, voltear, seguir tras
  una interrupción): antes cada pasada empezaba de cero. Test nuevo; el simulador completa la cúpula igual.
- El contexto del asistente dice cuánto varió la focal entre fotos.
- Sin probar en el iPhone: si el margen nuevo se hace incómodo a pulso (más «acércate / aléjate»).

## TrueDepth (cámara frontal de Face ID) y combinar dos escaneos (petición del usuario)

- **Profundidad por foto**: `ShotRecord.depthSource` (LiDAR, TrueDepth, estéreo) y `SessionManifest.hasMetricDepth`:
  solo LiDAR y TrueDepth, y no relativa, cuentan como metros (escala `DepthFusion` y `depthDataMap` de RealityKit vía
  `SampleFactory.Options.depthShots`); la estéreo sigue siendo solo comprobación. Las sesiones antiguas (fuente en la
  sesión) se leen igual.
- **iPhone**: botón «TrueDepth» en el modo manual (cualquier iPhone con Face ID): `builtInTrueDepthCamera` frontal con
  profundidad en cada foto (misma prueba de tamaños que el LiDAR), fotos y vista previa SIN espejo (una foto en espejo es
  otra pieza y no se uniría con las de la cámara trasera). La vista previa va al Mac («En vivo»): con la pantalla hacia la
  pieza, se sigue desde el Mac. Sin probar en un iPhone real.
- **Mac**: `SessionMerge` (clic derecho › «Añadir las fotos de otro escaneo», `scanit merge <destino> <origen>`): copia
  fotos, máscaras y profundidad con números nuevos, cada toma con su fuente, sin la pose de ARKit ni el punto de la cúpula
  del otro escaneo (otro mundo); el destino queda pendiente de procesar. La escala por profundidad se llama «TrueDepth»
  cuando viene de ahí.
- **Prueba sintética** (`scanit synth` con `--width/--height/--fov/--depth-source`): escaneo guiado de 60 fotos con un
  2 % de error en ARKit + escaneo «TrueDepth» de 24 fotos con otra cámara (1200 × 1600, 60°). Combinado: 84 de 84 fotos
  alineadas, escala por la profundidad, error en las medidas −0,6 / +1,2 / +1,0 % (solo guiado: +1,1 / +3,0 / +2,7 %).
  Un primer intento falló (RealityKit descartó las 24 fotos con profundidad) porque el generador sintético escribía la
  profundidad apaisada con fotos verticales; en el iPhone la profundidad ya se gira a la orientación de la foto.

## TrueDepth: ángulo, disparo libre y profundidad en metros (prueba real del usuario)

- **Ángulo con la frontal**: `DeviceHeading.compute(frontCamera:)`. El modo manual calculaba la inclinación con el eje de
  la cámara trasera; con la pantalla hacia la pieza salía al revés (en el escaneo real de las 17:34, fotos en picado
  guardadas a +5…+15°), así que el anillo nunca pasaba a 45° ni a superior. Test con la postura de la frontal.
- **Disparo libre** (`FreeViews`, modo manual con TrueDepth + AUTO): sin anillos ni sectores; dispara cuando el teléfono
  se para en una vista a ≥ 20° de todas las fotos de su grupo (normal, volteada o detalle se comparan solo entre sí). La
  primera foto espera 3 s (al activar AUTO la frontal te mira a ti), vibra en cada foto (la pantalla no se ve) y el anillo
  sigue la inclinación solo para etiquetar. Recorrer la media esfera da 40–90 fotos (test).
- **Profundidad TrueDepth en metros**: el iPhone guardó **disparidad (1/m)** con el formato de profundidad (bote a 17 cm →
  5,9; pared a 70 cm → 1,4; comprobado con el tamaño del bote en la foto). `DepthEncodingCheck` decide por la propia
  imagen (la pieza, según su máscara o el centro, está más cerca que su alrededor) y la escala y RealityKit leen metros.
  En el escaneo real: de 22 a 638 rayos coincidentes (MAD 0,7 %).
- **Todas las fotos TrueDepth con profundidad**: la frontal la daba solo alternando (1 de cada 3); ahora cada foto la
  pide, al mayor tamaño que la admite, y se reintenta activar la entrega tras confirmar el formato.
- **Prueba con los escaneos reales (copias)**: cúpula 17:23 + TrueDepth 17:34 combinados → 84 de 84 fotos alineadas,
  1709 rayos de profundidad. Pero las escalas no cuadran con el Ø 53 mm de internet: hoja Ø 56,5 (+6,5 %), TrueDepth
  Ø 50,3 (−5,1 %), ARKit ≈ 53,9. Pendiente: medir con regla la hoja impresa (A–B, C–D figuran como 140,00 exactos) y el
  bote, para saber qué fuente se desvía.
- **Disparo libre más rápido** (prueba real: una foto cada 13–60 s girando 20–35° entre ellas). La causa era la quietud:
  a 1/24 s el límite normal pedía < 0,07 rad/s durante 0,35 s, difícil con el teléfono al revés. Ahora la frontal se
  bloquea a 1/100 s como mucho (sube el ISO para la misma luz; la profundidad infrarroja no cambia) y el modo libre
  usa `AutoShutter.Configuration.free`: el giro que deja ≤ 8 px de trepidación (hasta 0,25 rad/s), pulso de 0,2 s,
  0,10 g y 0,8 s entre fotos. Toque suave al entrar en una vista sin foto (momento de pararse) y vibración en cuanto la
  foto está hecha, antes de guardarla. `-forceFreeCapture YES` fuerza el modo libre en el simulador (sin TrueDepth):
  dispara al ritmo de su órbita. Sin medir aún en el iPhone.

## Visor del Mac: teclas y puntos de profundidad (petición del usuario)

- **Cualquier tecla cerraba ReconStudio** viendo el modelo: una tecla que el visor no usa subía de `OrbitARView` a
  RealityKit, que la pasaba al contenedor, y el contenedor se la devolvía al visor; bucle sin fin hasta agotar la pila
  (dos informes de cierre del usuario). Ahora siguen por la cadena normal de AppKit; probado en la app de pruebas con
  el visor activo y en reposo (letras, espacio, retorno y flechas).
- **Capa «Puntos de profundidad»** (`DepthPoints`, `scanit depthpoints`): cada píxel de profundidad (1 de cada 6 por eje)
  de las fotos TrueDepth/LiDAR, puesto sobre el modelo con la pose de la foto y a la escala de la propia profundidad,
  coloreado por distancia a la malla (verde ≤ 1 mm, amarillo 1–3, naranja 3–8, gris lo que no es la pieza). En el
  escaneo TrueDepth real: 11 089 puntos de 8 fotos, 67 % a ≤ 3 mm, mediana 1,08 mm sobre la pieza.
- **Disparo con los botones de volumen** (modo manual, petición del usuario): `onCameraCaptureEvent` de SwiftUI (subir,
  bajar o el Control de Cámara). La foto se hace al soltar el botón y cuando el teléfono vuelve a estar quieto (los
  límites de AUTO, como mucho 0,8 s), sin el sonido propio del evento (ya suena el de la foto). El simulador no lo
  recibe (iOS solo lo pasa a una sesión de cámara real); sin probar aún en el iPhone.

## Escaneo TrueDepth de las 18.36 que no se reconstruía (petición del usuario)

- **Causa**: no era la profundidad. Con las máscaras de la pieza RealityKit falló en 13–15 s («processError») con
  cualquier detalle, incluso sin profundidad; sin ellas reconstruye (99 de 100 fotos). La pieza es oscura y lisa: con
  la máscara RealityKit solo veía la pieza, sin la hoja ni la mesa de donde saca los puntos para orientar las fotos.
  Las máscaras eran correctas (superpuestas a las fotos casan con la pieza).
- **Arreglo** (`AutoPipeline`): si RealityKit falla con las máscaras del iPhone, se repite una vez sin ellas. Sin
  máscaras reconstruía la escena entera (457 × 574 × 305 mm), así que ese reintento se acota a la caja de la pieza
  según las máscaras (`maskVolume`: puntos de la nube dispersa dentro de la silueta en ≥ 85 % de las fotos donde se
  ven, percentiles 1–99 % y 5 % de margen; `SilhouetteCarve.votes` admite ya otras poses). Resultado en una copia:
  103,7 × 117,0 × 163,6 mm, cobertura 95 %; queda un trozo plano de la hoja bajo la base (pendiente: recorte por el
  plano de la hoja en el modo manual).
- **Ajustes de cámara**: si se bloqueaba la óptica antes de la primera foto (aún sin sesión), no se guardaban en el
  escaneo (`camera` vacío). Ahora la sesión nueva los recoge.
- La profundidad TrueDepth de ese escaneo (99 fotos, 4493 rayos, MAD 1,0 %) sigue a −9 % de la hoja.
- **Recorte por el plano de la hoja en el modo manual** (petición del usuario): `CropVolume.make(sheet:mesh:paper:multiPass:)`
  — cilindro vertical a la hoja que envuelve lo que hay encima y el mismo corte de base que el modo guiado
  (`sheetBase`, con la medida del papel y tapa; sin tapa si hay fotos «Volteada»). `PartGeometry.currentCrop`,
  el paso «Aislando la pieza», el visor («Pieza aislada») y el inspector lo usan. En la copia del escaneo de las 18.36:
  103,7 × 117,0 × 163,6 → 83,8 × 117,0 × 162,0 mm, con 1149 vértices de hoja quitados por las siluetas.
- **Huella de la base para quitar solapas**: solo la sección de la pieza de 3 a 15 mm (con su interior relleno), no
  la sombra de toda la pieza: bajo una parte en voladizo (la cabeza del soplador) la hoja ya no queda protegida. Test
  `paperUnderAnOverhangIsRemoved`. Pendiente: bajo esa cabeza queda una lámina de hoja a más de 1,5 mm del corte
  (no se quita: una base fina de verdad con huecos podría confundirse con ella).

## Revisión del escaneo de las 18.36, giro del visor y tiempo de proceso (petición del usuario)

- **Modelo tumbado con TrueDepth**: a RealityKit se le pasaba la gravedad en los ejes del teléfono, que solo coinciden
  con los de la cámara trasera. `ShotRecord.cameraGravity` la gira para la frontal. Inclinación entre la vertical de la
  hoja y la del modelo en el escaneo real: 90,2° → 3,6° (con la trasera, 2–10°).
- **Giro del visor** (`OrbitFrame`): alrededor de la vertical de la cama por el centro de la base (sección del 4 al 12 %
  de la altura), mirando a media altura. Antes giraba sobre la Y del modelo por el centro de su caja: de lado en los
  escaneos tumbados y descentrado con voladizos. Un retoque de la malla ya no mueve la cámara.
- **USDZ**: RealityKit calcula entero cada modelo pedido; el USDZ y el OBJ costaban 76 s cada uno de 188 s. Nada de la app
  usa el USDZ: el proceso automático ya no lo pide (en «Reconstruir» sigue siendo opcional).
- **Máscaras del modo manual**: corrige lo dicho en la sección anterior («las máscaras eran correctas» salió de mirar una
  sola foto). Medido contra la malla, 23 de 91 cogían la hoja, el portátil o una silla (IoU < 0,5). No eran la causa del
  fallo de RealityKit (con solo las fotos de máscara buena también falla: necesita ver la hoja), pero sí estropeaban los
  ajustes por silueta. Ahora se rehacen con la malla antes de usarlas (`PartMasks.madeWithoutRegion`).
- **Escala de la hoja**: la hoja está impresa al ~92 %. Enderezando las fotos sobre el plano de los códigos, el papel del
  escaneo del bote mide 235 × 301,5 mm «de hoja» (proporción 1,28: Carta, 215,9 × 279,4 mm; un A4 daría 1,41). Todo lo
  escalado con ella sale ~8 % grande; corregido, el bote queda en Ø 52,1 × 191,8 mm (ARKit: 190–194) y la profundidad
  TrueDepth a un 2–3 %. En la app A–B y C–D figuran como 140,00: falta medirlas con regla (deberían dar ~129 mm).
- **Tiempo medido** en una pasada limpia de ese escaneo (100 fotos, primera vez): 218 s → 151 s (−31 %), contando los 8 s
  de rehacer las máscaras; de 91–97 fotos con máscara, las malas (IoU < 0,5) bajan de 23 a 6. Reparto actual: orientar
  las fotos ~33 s, malla y texturas ~74 s, intento con máscaras que falla ~14 s, fotos y máscaras 11 s + 8 s.

## Hoja pegada a la base y cuánto aporta TrueDepth (petición del usuario)

- **Hoja pegada bajo un voladizo**: los votos por silueta contaban todas las fotos, y donde la pieza tapaba el trozo de hoja
  este caía «dentro». Junto a la base (8 mm) ahora solo votan las fotos en las que el vértice se ve
  (`SilhouetteCarve.visibleVotes`, rayo cámara–vértice contra la malla; 0,7 s). Soplador: la lámina desaparece y la base
  queda tapada. Bote guiado: 68,4 × 69,9 → 64,3 × 65,6 mm. Hub: mismas medidas.
- **Precisión de TrueDepth**, medida contra algo conocido, tras calibrar y promediar todas las fotos: error repetible de
  0,5–0,7 mm en la hoja (plana). En el bote (redondo) la malla sola se aparta 0,24 mm; corregida con la profundidad, 0,31.
  En las caras del soplador difieren 0,6–0,8 mm (el error del sensor) y donde más discrepan (4 mm, rincón entre mango y
  cabeza) es la profundidad la que redondea el rincón. **No se fusiona con la malla: la empeoraría.**
- **Profundidad que recibe RealityKit**: calibrada o con su sesgo da la misma malla. Sin ella, el bote (22 fotos) empeora de
  0,31 a 1,0 mm de falta de redondez; el soplador (100 fotos) queda igual. Ayuda cuando hay pocas fotos.
- **Escala TrueDepth**: valor = 1/distancia + 0,205 (`DepthEncoding.trueDepthOffset`), ajustado contra el plano de la hoja en
  tres escaneos. Respecto a la hoja: 0,911 / 0,912 / 0,898 → 0,952 / 0,946 / 0,938. Con ella el bote mide Ø 52,7 mm (53
  nominal). Apunta a una hoja impresa al ~94 %, lo que da un A4 ajustado a Carta (A–B ≈ 132 mm); la medida por los bordes
  del papel daba ~92 %, con un exceso parejo de ~2,5 mm por lado. Falta la medida con regla.

## Captura única: comprobación, cúpula, TrueDepth y revisión en un solo escaneo (petición del usuario)

- **Un escaneo, dos cámaras**: ARKit y la frontal no pueden usar la cámara a la vez. Al completar la cúpula, «Seguir con
  TrueDepth» para ARKit, abre la frontal y guarda sus fotos en la misma sesión (`CaptureModel.enterFrontPass`), con su
  profundidad y sin pose de ARKit. Los ajustes de cámara del escaneo siguen siendo los de la trasera.
- **Guía de la pasada frontal** (`FrontPassGuide`): 12 fotos abajo, 12 a media altura y 6 desde arriba (menos con «Media
  vuelta» o «Solo de frente»), separadas 15°; distancia buena 14–26 cm, sacada de la profundidad de cada foto. Va por voz
  (`VoiceGuide`, se apaga en Ajustes), con vibración, y los botones de volumen también disparan.
- **Antes de empezar**: `SheetSizeCheck` compara dónde ve ARKit los códigos con las medidas de la hoja (avisa si se aparta más
  de un 4 %) y `PartAppearance` mira cuántos puntos encuentra ARKit en la pieza y su brillo. Los umbrales (12 puntos, brillo
  0,18) son una primera estimación: falta ajustarlos con el iPhone.
- **Revisión**: al acabar la cúpula, con la pieza en su sitio, ofrece repetir las fotos movidas (`GuidedShutter.reopen`) y
  avisa si la hoja se movió (> 15 mm o 5°); al final, resume lo que falta.
- **Exposición de la frontal**: en el escaneo de las 18.36 se perdió el bloqueo (100 fotos a 1/24 s, ISO 200–640). Ahora se
  mide sobre la pieza, se comprueba antes de cada foto y se vuelve a aplicar si se perdió (también al conectar la vista en vivo
  del Mac, que cambia las salidas de la cámara), y si una foto sale con otra exposición se avisa. La causa exacta no está
  confirmada: hay que verlo en el iPhone.
- De paso: las fotos de la cúpula ya no pueden quedar marcadas como TrueDepth por tener ese modo elegido en el manual.
- Simulador: `-simSheetScale 0.94`, `-simPlainPart YES`; la cámara simulada hace también de frontal.


## La IA consulta la profundidad: `compare_with_depth` (petición del usuario)

- Herramienta de solo lectura en `AssistantToolbox`, así que la tienen a la vez el asistente de ReconStudio y Claude por MCP.
  `DepthFidelity` proyecta la pieza que se imprime en cada foto con profundidad en metros (TrueDepth, LiDAR), la compara con
  el mapa (igualando la escala y el sesgo de cada foto), promedia por celdas de 6 mm y señala zonas R* de 2 mm o más solo si
  dos mitades independientes de las fotos coinciden. Con imagen: rojo sobresale, azul falta, gris ≤ 1 mm.
- Los rincones y los 8 mm junto a la hoja salen aparte, como dudosos. El informe y las instrucciones dicen a la IA que el
  sensor falla 0,5–0,7 mm: sirve para confirmar o descartar errores de varios mm, no para mover la superficie.
- En escaneos reales (1–4 s): bote, 92 % a ≤ 1 mm y 100 % a ≤ 2 mm; soplador, 76 % y 94 %, una zona fiable (R1, 2,4 mm bajo la
  cabeza) y el reborde de hoja del pie entre las dudosas. Sin profundidad, lo dice y remite a `compare_with_photos`.


## Rehacer la pieza con formas exactas por MCP (petición del usuario)

Punto de partida: en el escaneo de las 18.36, Claude no arregló la malla; modeló el soplador desde cero y lo ajustó a las fotos
con código escrito a mano para esa pieza. Aquí ese método es del motor y sirve para cualquier pieza.

- **Modelo de formas** (`ShapeModel`, `ShapeSolid`, `ShapeMesher` en ScanCore): prismas, cilindros y conos, esferas, revolución,
  envolventes, grabados, relieves y texto, con unión, corte, empalmes, espejos y repeticiones. Todas las medidas pueden ser
  parámetros con nombre o expresiones ("ancho/2 - chaflan"). Se evalúa como distancia con signo y se malla con aristas vivas y
  siempre cerrada (el reparto de vértices se decide por cara de celda; antes un relieve de texto dejaba 12 bordes abiertos).
- **Ajuste a las fotos** (`PhotoFit`): el contorno se busca en la foto a resolución completa, a fracción de píxel
  (`PhotoContour`; la máscara solo dice por dónde), y se mueven a la vez medidas, cámaras, óptica y hoja. En el soplador, de
  números a ojo (±3–5 mm en 18 medidas) a 0,18 mm de error típico en 3 s; la malla escaneada queda en 0,27.
  - Comprobación independiente: sin usar la hoja, sus esquinas pasan de 1,56 a 0,69 mm; con el TrueDepth, que no interviene,
    coincide a ≤ 1 mm el 97 % de la superficie medida (malla original, 83 %; versión de Claude, 95 %).
  - **Recolocar las cámaras solo vale con el modelo exacto.** Contra la malla escaneada heredan sus abolladuras (la coincidencia
    con el TrueDepth bajaba del 82 al 66 %): el proceso automático y todo lo que trabaja con el escaneo siguen con las poses de
    RealityKit. Se guardan aparte (`exports/camera_refine.json`).
  - El iPhone da como centro óptico de la frontal el centro justo de la foto (un valor de relleno): se ajusta, uno por cámara.
  - Los cientos de puntos de un contorno no son independientes: cuentan como 12 por foto. Contándolos todos, los errores
    comunes de las máscaras estiraban la pieza (el ancho cambiaba un 3 % solo con más vueltas).
- **Medir en las fotos** (`PhotoTools`): una cara puesta de frente con regla en mm, un mapa de relieve que junta varias fotos (saca
  las líneas y las letras de una pieza negra), zoom a resolución completa, puntos situados entre fotos y cortes con polígonos y
  círculos en mm.
- **Se imprime sin tocar el escaneo** (`ExactModel`, `PrintPrep.exactModel`): vive en `exports/exact/` por versiones, se deshace, y
  sigue en su sitio si cambia la escala o se vuelve a procesar (por los centros de las cámaras).
- Herramientas MCP nuevas: `modeling_guide`, `face_photo`, `zoom_photo`, `locate_points`, `section_part`, `build_model`, `edit_model`,
  `get_model`, `fit_model`, `apply_model`, `use_model`, `import_model`, `set_scale` y `export_part`.
- De paso: `compare_with_photos` baja de 34 a 0,5 s con mallas grandes y ya no cuenta medio píxel de más; y una base ya limpia no
  crece 1 mm de altura al cambiar la escala.


## La IA, solo por MCP, y su panel en la app (petición del usuario)

- **Fuera la IA interna**: se quitan los proveedores (Claude, OpenAI, Gemini), las claves, el chat, los precios y «Mejorar con IA al
  terminar». La app no guarda claves ni habla con ningún servicio.
- **La app es el servidor MCP**: `ReconStudio mcp` arranca el mismo ejecutable sin ventanas (`ReconStudioMain.serveMCPIfAsked`), así
  que conectar una IA es apuntar a la app y el servidor se actualiza con ella. `MCPServer` pasa a ReconEngine (lo comparte
  `scanit mcp`). Las instrucciones no nombran a ningún LLM. Manda avisos de progreso si el cliente los pide.
- **Panel IA** (inspector, junto al visor):
  - En vivo: el servidor escribe `exports/ai_activity.json` (qué hace, por qué, con qué imagen) y la app lo lee cada medio segundo.
    El borrador del modelo se ve en el visor mientras se dibuja y mientras se ajusta (cada 3 vueltas).
  - Qué revisar: `report_findings` (el LLM la llama al terminar) y lo que el modelo marca como supuesto; «Ver» lo señala en el visor.
  - Medidas: se corrigen escribiendo un número (`ModelWorkshop.setMeasures`): sale una versión nueva y la medida queda fija para la IA.
  - Línea de tiempo: cada cambio guarda cómo quedó la pieza (`exports/ai_history/`), quién lo hizo y por qué; se ve en cualquier
    punto y se puede volver a él.
  - Permisos (`ai_settings.json` junto a los escaneos): cambiar la pieza y ver las fotos. El servidor los lee en cada llamada.
- Encontrado al mirar el resultado: las mallas exactas salían con las caras hacia dentro (en el visor se veía el interior). Las
  pruebas medían el volumen sin signo; ahora lo miden con signo.
- El visor separa las normales en las aristas vivas: una pieza de caras planas ya no sale con sombras de goma.
- Sin ver en pantalla: el panel y las mallas del visor se comprobaron dibujándolos fuera de pantalla con datos reales
  (`PanelSnapshot`, `StageSnapshot`), no manejando la app.


## Prueba a ciegas del MCP y lo que salió de ella

Un LLM sin conocer el proyecto, solo con el MCP y una copia del escaneo de las 18.36, rehízo el soplador solo (0,17 mm frente a las
fotos, 97 % de acuerdo con el TrueDepth, 68 llamadas) y apuntó lo que le estorbó. Se ha arreglado:

- **El ajuste cambiaba el tamaño cada vez que se repetía** (la cabeza pasaba de 40,2 a 39,5 mm con el mismo error). Focal, tamaño y
  distancia se compensan entre sí y nada sujetaba la escala. Ahora la focal y el estirado de la hoja casi no tienen holgura, cada
  ajuste empieza con la hoja donde quedó (`CameraRefinement.sheet`) y nunca se acepta un estado peor que el de partida. Cuatro
  ajustes seguidos: 40,17 → 40,21 mm. El radio del bote sale 28,31 mm con 22 fotos y 28,27 mm con el otro escaneo, de 60.
- **La altura de la base no se podía saber** (la sombra falsea el contorno junto a la mesa). `fit_model` apoya el punto más bajo en la
  hoja, con fuerza limitada por si al modelo le faltan unas patas, y casi no cuenta el contorno a menos de 4 mm de ella.
- **Comprobar antes de aplicar**: `inspect_topology`, `compare_with_depth`, `compare_with_photos` y `find_defects` aceptan
  `mesh: "draft"`; `build_model`, `edit_model` y `fit_model` dicen si el borrador sale cerrado y qué partes han quedado sueltas.
- **Malla limpia siempre**: las virutas entre cortes (menos de 1 mm³) se quitan y las paredes más finas que una celda se sueldan. Un
  caso daba 1,9 millones de triángulos y 26 aristas mal unidas; ahora, en los tres modelos de esa prueba, unos 200.000 y entre 0 y 2.
- **Mucho más rápido**: los hilos se estorbaban al leer el mismo modelo. Con una copia por hilo (`DistanceField.parallel`), en una
  pieza de 27 partes: mallar y simplificar, 5,6 → 2,2 s; ajustar, 91 → 7 s (la primera medida, con otra prueba en marcha); aplicar, 82 → 10 s.
- **`face_photo` proyecta sobre la superficie del modelo**, no sobre un plano: el centro de la rejilla, hundido, salía corrido unos 3 mm.
  Admite caras inclinadas (`frame`), la cara entera sin `rect`, y dice cuánto engaña el ángulo de la foto. `locate_points` acepta
  puntos leídos en `face_photo`. `list_photos` dice desde dónde mira cada foto con los mismos ángulos que `view_part`.
- `repeat` en grabados y relieves; aviso cuando una medida topa con su mínimo o máximo; las fotos con la máscara mala ya no
  opinan sobre qué le falta a la pieza; un retoque que no cambia nada no se guarda; mensajes contradictorios corregidos.
- Las instrucciones del servidor empiezan por elegir camino: pieza fabricada, formas exactas; pieza orgánica, retocar la malla.

Pendiente: no se ha repetido la prueba a ciegas con estos cambios ni se ha probado con Codex o Gemini. Un test del enlace en vivo
(`previewStateIncrementalSyncAndFeedback`) falló una vez con el Mac compilando y no se ha podido reproducir en 14 repeticiones.


## Ver cómo evoluciona la pieza (petición del usuario)

- La línea de tiempo era una lista. Ahora, además, **se recorre en el visor**: botón «Evolución» junto al encuadre, o «Ver cómo ha
  evolucionado» en el panel IA. Barra con reproducir, adelante y atrás, los momentos en una línea que se arrastra, quién lo hizo, el
  error frente a las fotos (antes → ahora) y el tamaño.
- **También los borradores** (`Evolution`): antes, una pieza rehecha en veinte pasos salía como un solo cambio. Cada `build_model`,
  `edit_model` y `fit_model` guarda su forma en `exports/ai_history/` (0,5–2 MB; los 40 últimos) con un título hecho a partir de lo que
  cambió («Añade cubo y ranura alta»). En el panel van plegados bajo el cambio al que llevaron.
- **Qué cambió**: la pieza pintada en naranja (añadido) y azul (quitado) respecto al paso anterior o al inicio, con la parte de la
  superficie que se movió más de 0,15 mm.
- Antes de cada cambio se guarda cómo estaba la pieza, también si venía de cambios anteriores a esta función. De los cambios viejos
  solo hay texto: se dice.
- Encontrado al verlo en pantalla: con «Textura», un modelo exacto salía negro con los bordes blancos (la malla del escaneo pegada
  encima no sigue las aristas vivas). Ahora se pinta el propio modelo con los colores del escaneo (`ViewerLayers.painted`).
- «Aplicar el cambio» salía en Medidas sin haber tocado nada, por el redondeo del campo. Mientras se aplica un modelo se sigue
  viendo el borrador, no el escaneo de antes.
- Comprobado en pantalla con la app y copias de dos escaneos (soplador y bote): modo en vivo, recorrido, diferencias y textura.


## Vídeo de demostración (petición del usuario)

- «Grabar vídeo de demostración…» (botón de cámara del visor, menú Sesión ⇧⌘D, o Exportar): la pieza girando 10, 20 o 30 s, o cómo ha
  ido evolucionando, con los momentos que caben repartidos en el tiempo. Horizontal, vertical o cuadrado; fondo claro u oscuro; con
  la textura de las fotos o solo la forma; con o sin texto. Se ve en bucle antes de guardarlo o compartirlo.
- No graba la pantalla: `DemoRecorder` dibuja cada fotograma fuera de ella (RealityKit, al doble de tamaño y reducido) y lo pasa a
  H.264, 1080p a 60 fps. Diez segundos de vídeo se graban en unos 3 s y ocupan entre 2 y 8 MB.
- Una vuelta cada 10 s, así que acaba donde empieza y se puede poner en bucle. Con 20 s la cámara sube; con 30 s, además, se acerca y
  el texto se aparta. La distancia se calcula para que quepa entera en cualquier postura.
- De paso, la textura de un modelo exacto llega hasta 6 mm del escaneo (antes 3): quedaban manchas blancas donde estaba abollado.


## Estabilidad y rendimiento de las dos apps

Repaso completo antes de la primera prueba real de la captura unificada (cúpula y TrueDepth) en un iPhone 15 Plus.

### iPhone

- **«Completar TrueDepth» no disparaba nunca**: comparaba las vistas nuevas con las de la primera pasada y las daba por hechas. Ahora
  solo cuenta las de esa tanda. Tampoco se dispara solo con el móvil demasiado inclinado (más de 12°, sale el techo) ni si no hay nada a menos de 50 cm.
- **Piezas bajas**: el anillo bajo podía no alcanzarse nunca. A los 22 s sin fotos se da por imposible y sus vistas pasan al medio.
- **Fallos que no se veían**: si ARKit falla o una foto a máxima resolución no llega en 6 s, se dice y hay «Reintentar». Una llamada
  a mitad del escaneo ya no deja la cámara congelada. Los avisos de la pasada con la pantalla hacia la pieza también se dicen en voz alta.
- Falso aviso de «la hoja se movió» al girar la pieza a propósito; una foto que llegaba tarde contaba para la pasada siguiente.
- **Escaneos a medias**: «Dar el escaneo por terminado» en la bandeja, para los que se quedaron sin cerrar y el Mac no procesaba.
- **Batería y calor**: al terminar se apagan la cámara y ARKit (en el simulador, 0,4 % de CPU) y la pantalla puede apagarse. El envío
  al Mac sigue si se cambia de app.

### Vista previa del Mac en el iPhone

Llegaba a 512 px, sin textura y con media mesa dentro. Ahora es solo la pieza, a 1280 px y con su textura, y aparte el mapa de lo que
falta. Se recorta con el plano de la mesa y el punto al que miran las cámaras: el cilindro que mandaba el iPhone cortaba el bote por la mitad.
Sigue siendo una reconstrucción rápida: el modelo final sale con todas las fotos a tamaño completo.

### Mac

- **La app creaba varios modelos de datos a la vez** (`@State var model = StudioModel()` hace uno cada vez que SwiftUI rehace la escena):
  los de sobra seguían vigilando la biblioteca y retomaban procesos. En una prueba se lanzaron dos reconstrucciones del mismo escaneo con
  2 s de diferencia, y «Detener» solo paraba una. Ahora hay uno (`StudioModel.main`) y, además, un cerrojo por escaneo.
- **Cancelar o fallar ya no estropea el resultado anterior**: vuelve su informe. Un proceso interrumpido se retoma al abrir, tres veces como mucho.
- **Dos programas escribiendo a la vez** (la app y una IA por MCP): los cambios de `session.json` y de la línea de tiempo van con cerrojo.
- «Nuevo escaneo» o reenviar desde el iPhone conserva la preparación, las máscaras rehechas en el Mac y las fotos añadidas de otro escaneo.
- **Memoria**: el visor suelta la pieza mientras se reconstruye; las siluetas se liberan a los 45 s; las texturas se comparten. (Aquí
  también se llamaba a `malloc_zone_pressure_relief`, que resultó no servir para nada: ver la sección siguiente.)
- Sin carreras de datos con Thread Sanitizer en las dos baterías de pruebas (pasado antes de los últimos cambios de esta tanda).

### Volver a procesar conserva lo que hizo la IA (petición del usuario)

- La reconstrucción nueva sustituía a la malla y con ella se iban las mallas hechas fuera, y la limpieza y los retoques se volvían a
  aplicar a ciegas donde estaban. Ahora (`KeptPiece.swift`), justo antes de sustituirla, **la pieza tal como está pasa a ser una versión más**
  (`ExactModel.kept`) que se recoloca con las cámaras en común y es la que se sigue imprimiendo. Vale para cualquier forma de
  reconstruir (automática, manual, por MCP o con `scanit`), porque se hace en `ReconRunner`.
- **El escaneo nuevo, a un clic**: «Usar el escaneo nuevo» en el aviso o en la línea de tiempo. Es un cambio más; «Volver aquí…» recupera
  la pieza, y volver a un punto de antes del reprocesado da la forma de entonces, no los ajustes de entonces sobre otra malla.
- Una malla cambiada fuera de la app se reconoce por la fecha de la reconstrucción (`bench.json`; `auto.json` se reescribe por otros
  motivos y con él se habría perdido el soplador de las 18.36) y además se copia tal cual en `exports/replaced/`.
- La medida real (calibre o `set_scale`) y los puntos de las cotas ya no se borran: se trasladan, también los que guarda la línea de
  tiempo para deshacer. `processing_status` avisa a la IA de que se conservó la pieza y de cómo pasar al escaneo nuevo.
- Las pruebas cazaron que la pieza conservada volvía a compensarse y ajustarse a las cotas, que ya llevaba dentro.
- **También los colores**: la versión limpia del bote traía su etiqueta entera y, al reprocesar, el visor la pintaba con los recortes de
  fotos del escaneo nuevo. La versión conservada recuerda de dónde salió (`ExactModel.colors`) y se pinta con su textura.
- Comprobado con copias de los dos escaneos reales y reconstrucción completa: bote 56,92 × 56,92 × 207,04 → 56,91 × 56,91 × 207,04 mm;
  soplador 77,45 × 117,10 × 160,11 → 77,36 × 117,10 × 160,15 mm (la escala de la hoja se vuelve a medir). En la app: usar el escaneo
  nuevo y volver a la pieza, con el STL al día en los dos sentidos.

Sin comprobar: nada de esto en un iPhone real todavía (sí en el simulador), ni el consumo en una sesión larga con la cámara de verdad.


## Uso de recursos: CPU, GPU, memoria, fugas y bloqueos (petición del usuario)

Medido con la app de verdad (Instruments, `sample`, `footprint`, `leaks`, Thread Sanitizer), no a ojo.

| | Antes | Ahora |
|---|---|---|
| Mac, abrir un escaneo: CPU | 40,5 s | 6,4–8 s |
| Mac, memoria con un escaneo abierto | 979–1137 MB | 430–510 MB |
| Mac, 24 cambios seguidos entre dos escaneos: CPU | 85 s | 18 s |
| Mac, cambiar entre Modelo, Fotos y Diagnóstico: hilo principal ocupado | 65–69 ms | 12–16 ms |
| Mac, cambiar de panel (Proceso, Escala, IA, Exportar) | 63–106 ms | 25–52 ms |
| `find_defects` por MCP | 4,3 s | 1,8 s |

**Fallos encontrados**

- **Un clic derecho sobre el visor cerraba la app** (también en la versión instalada): el evento iba del contenedor al visor y vuelta, sin
  fin, hasta agotar la pila. Es lo mismo que pasó con las teclas; ahora ningún evento puede dar más de una vuelta, y hay una prueba con todos.
- **iPhone**: si el servicio de cámara no contestaba a un disparo (una llamada, un reinicio), el escaneo se quedaba esperando para siempre.
  Tope de 15 s y aviso para repetir la foto.
- **Mac**: si otro programa retenía el cerrojo de un escaneo (una IA suspendida a mitad), la app se habría quedado colgada. Espera 4 s y sigue.

**De dónde salía el gasto**

- macOS se guarda los bloques grandes ya liberados y no los suelta (1,2 GB en una prueba aislada). `malloc_zone_pressure_relief` no los
  devuelve; `MallocLargeCache=0` sí, sin gastar más CPU. Va en el Info.plist, y el servidor MCP y `scanit` se relanzan con él.
- Pintar una pieza exacta buscaba el punto más cercano millones de veces, con un `Set` nuevo en cada una y una vez por esquina repetida:
  rejilla seguida en memoria y esquinas compartidas, 23 → 1 s de CPU, mismo resultado (prueba contra la búsqueda exhaustiva).
- Pasar rápido por varios escaneos los preparaba todos hasta el final para tirar el resultado: ahora se cancela.
- La codificación del TrueDepth se volvía a deducir leyendo todos los mapas en cada carga. Texturas comprimidas en la GPU (ASTC) y
  vértices compartidos. Miniaturas de Fotos con tope de 64 MB (podían llegar a unos 300).
- **Tirón al cambiar de pestaña**: se destruía una vista y se construía la otra justo cuando el cristal empezaba a moverse. Ahora se quedan
  montadas (`KeptTabs`), Fotos y Diagnóstico se preparan solas, y se quitó `ViewThatFits` (la mitad del tiempo). Se mide con
  `TABBENCH=<carpeta> swift test --filter TabBench`.

**Lo que está bien**

- Sin carreras de datos: las 343 pruebas con Thread Sanitizer, 0 avisos.
- Sin fugas: 192 bytes en el Mac, 0 en el servidor MCP (172 MB tras 18 consultas; se cierra al irse la IA), 1,6 KB en el iPhone simulado.
- Tras recibir 100 fotos en vivo, con vistas previas y proceso completo, el Mac vuelve a 135 MB y 0 % de CPU. En reposo, 0,2 %.
- El proceso completo llega a 6,1 GB, casi todo de RealityKit; CPU media, 3 núcleos.
- iPhone 15 Plus real, apuntando: 62 % de un núcleo (lo nuestro, un 9 %; el resto, ARKit y RealityKit), 396 MB sin crecer, temperatura
  normal. Un tirón de medio segundo al abrir es la puesta en marcha de RealityKit. En el simulador, dos escaneos seguidos: 92 y 92 MB.

**Para la prueba real**: el iPhone apunta cada 10 s memoria, CPU, temperatura y batería, y lo guarda en el escaneo (`usage` en
`session.json`). Sin medir todavía: un escaneo entero en el iPhone.

## Neural Engine: siluetas con recuadro y aviso de lente sucia (petición del usuario)

**Qué usa ya el ANE** (medido con Instruments › Neural Engine y con el perfil del iPhone 15 Plus): la silueta en vivo, las
máscaras de las fotos en el Mac, parte de la lectura de los códigos de la hoja y una red de la propia `PhotogrammetrySession`
(lo decide Apple). Reparar, medir y exportar no son redes: van en CPU y GPU. De los 151 s de proceso del soplador, 147 son la
reconstrucción de Apple, así que el ANE no acelera el proceso; donde ayuda es en la calidad de las siluetas.

**Siluetas** (`BoxSegmenter`, macOS 27). `GenerateForegroundInstanceMaskRequest` separa «lo que destaca»: con el soplador negro
delante de un ventilador negro se llevaba los dos. `GenerateIterativeSegmentationRequest` recibe un recuadro y devuelve ese
objeto. Fotos con solape < 0,85 con la pieza reconstruida:

| | Soplador (99) | Aerosol (96) |
|---|---|---|
| Máscaras del iPhone (a ciegas) | 38 | 0 |
| Método anterior, con la malla | 19 | 0 |
| Recuadro de la malla | **0** (solape medio 0,889 → 0,939) | 0 (0,949 → 0,951) |

En el hub con cable coge el conector USB entero, que el anterior cortaba. Tarda 7–8 s por 100 fotos (antes 11): van 4 a la vez.
- El recuadro tiene que ser ajustado: con un 15 % de holgura fallan 12 y con un 30 %, 80. Por eso no se usa con el cilindro del
  iPhone ni antes de reconstruir, y antes de calcularlo se quitan los restos de hoja pegados a la malla (con ellos fallaban 12).
- Cada silueta se comprueba con la malla: tiene que llenar el recuadro y contener el 75 % de la pieza. Si no, o si algo falla,
  esa foto sale con el método anterior.
- Si las máscaras de antes se salen del recuadro en más del 60 % de las fotos, a la malla le falta un trozo: se usa el método
  anterior, porque el recuadro lo escondería.
- El modelo (~50 MB) lo descarga Vision una vez para todo el Mac. Sin red o con macOS 26, método anterior.
- Dos programas compilando el modelo a la vez (app y servidor MCP) fallan los dos y siguen fallando hasta cerrarse: el primer uso va
  por turnos (`FirstUse`, cerrojo de archivo).
- Los escaneos ya procesados rehacen sus siluetas al volver a procesar, una vez. Lo que hizo la IA se conserva igual.
- La caché de `compare_with_photos` no se enteraba de que las máscaras habían cambiado: ahora sí.

Probado y descartado: puntos de fondo en los códigos de la hoja (68 malas), un solo punto en vez de recuadro (44), recuadro sacado
de la profundidad TrueDepth (83: el plástico negro devuelve muy poca señal), fundir el borde de los dos métodos (igual, y el doble de
lento). Con siluetas buenas RealityKit sigue sin poder reconstruir el soplador con máscaras: no era culpa de ellas, sino de que sin el
fondo la pieza negra no da puntos.

**De paso, un fallo del segundo intento.** Cuando RealityKit no puede con las máscaras se repite sin ellas, acotado a una caja
sacada de los puntos sueltos. Un aerosol de 207 mm salió de 166: la tapa, brillante, no tenía puntos. La caja incluye ahora también
el casco visual de las siluetas (`AutoPipeline.maskHull`): 87 × 87 × 246 mm con margen en el aerosol y 113 × 136 × 205 en el soplador.

**Lente sucia** (`LensCheck`, iPhone). `DetectLensSmudgeRequest` viene en el sistema. En 29 fotos reales limpias da 0,00–0,03 y con un
velo simulado, 0,98–1,00; pero también salta con una imagen movida o muy desenfocada. Por eso:
- apuntando, se mira un fotograma por segundo y solo con el teléfono quieto; escaneando, en las propias fotos (también con la frontal y
  en modo manual);
- avisa con 4 lecturas altas seguidas y se quita con una sola limpia; demostrado que está limpia, mira 1 de cada 6;
- con la pantalla hacia la pieza lo dice la voz.

**Sin probar**: el aviso con una lente sucia de verdad y su coste en el iPhone (en el simulador, `-simDirtyLens YES`).

## MCP y enlace iPhone–Mac: fallos, protocolo nuevo y fotos que faltan (petición del usuario)

**Medido antes de tocar nada.** Con los dos escaneos reales, las fotos llegan al Mac en 0,6 s (9 MB/s) y 3,1 s (3,5 MB/s, con una de
125 s); el protocolo da 44 MB/s en local. La velocidad la pone la Wi‑Fi: lo que faltaba era aguantar los cortes y hablar en las dos
direcciones. El MCP: 41 herramientas (~9.300 tokens), atendidas de una en una.

**Fallos del MCP**
- **«latest» podía ser otra pieza.** Si llegaba un escaneo del iPhone a mitad del trabajo, «el último» pasaba a ser ese. Ahora se queda en
  el que se está usando: para mirar sigue y avisa; para cambiar algo, pide el id. Un nombre que vale para varios también lo dice.
- **No se podía cancelar.** Las líneas se leían de una en una: una señal esperaba a que acabara la herramienta (2,9 s medidos) y
  `notifications/cancelled` ni se veía. Ahora se reparten al llegar; las herramientas van por turno entre ellas y lo cancelado no se
  contesta. Un cambio a medias no se corta: el que llega a hacerse queda en la línea de tiempo.
- **Respuestas vacías.** Pedir mal (`get_part_photos` sin decir cuáles) devolvía nada. Ahora dice qué falta y qué sobra.
- **Versión antigua tras actualizar.** El servidor mira si su programa cambió en el disco (entero y bien firmado) y, sin nada a medias, se
  convierte en el nuevo en el mismo proceso (`Relay`, `execv`), guardando con quién hablaba y en qué pieza. Probado: 7,8 s.
- `initialize` decía que sí a cualquier versión del protocolo, y el servidor se contaba a sí mismo como «ReconStudio está abierto».

**Protocolo 2026-07-28** (sigue hablando los anteriores): `server/discover`, versión y capacidades en cada petición, `resultType`,
`subscriptions/listen`. Y lo que aporta:
- **Tareas**: `request_processing` y `request_photos` devuelven una; la IA se entera sola al terminar. No se guarda nada: el
  identificador dice el escaneo y la petición, y el estado se lee del disco. Para programas sin tareas, `processing_status` con
  `wait_minutes`.
- **`ask_measurement`**: un cuadro para teclear una medida, si el programa sabe; si no, que la pregunte la IA.
- Cada herramienta dice si solo mira (`readOnlyHint`).

**Fotos que faltan** (`PhotoRequest`). Las pide la IA (`request_photos`) o el botón de Diagnóstico (zonas poco vistas y huecos grandes). Al
iPhone le llega cada vista con una imagen de cómo tiene que verse; tres fotos de cada una. Vuelven como un escaneo corto
(`complements`) que no sale en la lista: se suma al original y se procesa. Como la pieza ya no está donde estaba, esas fotos van con el
fondo quitado, sin gravedad, y no cuentan para la escala de la hoja. El resultado dice cuántas han encajado.

**Enlace**
- Señal cada 2 s y aviso del sistema cuando la red deja de servir: el corte se nota en ~8 s (antes ~25) y se vuelve a enlazar a los
  0,4 s, 0,8 s, 1,6 s…; al volver la app o la red, al momento. Un Mac que deja de oír a un iPhone lo da por ido a los 20 s.
- Clave propia por iPhone: el código de 6 cifras solo se usa la primera vez (ver README, «Seguridad del enlace»). El Mac tiene siempre
  claves de reserva ya aceptadas, así que emparejar no reinicia el receptor. Solo con la app firmada por un equipo: con la firma suelta de
  una compilación de desarrollo, macOS pide permiso para leer el Llavero y la app se queda parada.
- `features` en el saludo: cada equipo solo usa lo que el otro entiende. No hace falta actualizar las dos apps a la vez.

**Un fallo que ya estaba**: `ShotRecord.mergedFrom` no se escribía en `session.json`. Al combinar dos escaneos y volver a sincronizar el
iPhone, las fotos añadidas se perdían. Una prueba compara ahora todos los campos con lo que se escribe.

**Probado**: de punta a punta con la app de pruebas del Mac, el simulador y un cliente MCP escrito para esto (petición → iPhone → tres fotos →
suma → proceso → la tarea termina sola con «0 de 3 colocadas», porque la pieza del simulador es otra). El iPhone vuelve en 1,5 s con el Mac
reiniciado, otro código y la app recompilada.

Y con fotos reales, si RealityKit encaja las de otro día: 6 fotos a 48 MP del aerosol de las 16:20 sumadas a su escaneo guiado de las
17:23 (60 fotos a 12 MP, la pieza en otro sitio). Colocadas todas las que se usaron (62 de 62), y el resultado pasa de
66,1 × 68,1 × 207,9 mm con 28.000 triángulos a 61,2 × 60,9 × 212,0 con 90.000 (el diámetro real ronda los 57). De ahí salió otro
arreglo: la poda tiraba 2 de las 6 por comparar su nitidez con la de la otra cámara; ahora cada tanda se compara consigo misma.

**Sin probar**: el iPhone real y Claude Code con el protocolo nuevo.
