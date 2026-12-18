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
