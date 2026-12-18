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
