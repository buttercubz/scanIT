import Foundation

/// Un paso de las guías de uso. El texto admite Markdown en línea (`**negrita**`).
public struct GuideStep: Sendable, Identifiable, Equatable {
    public var id: String
    /// Símbolo SF.
    public var symbol: String
    public var title: String
    public var text: String
    public var points: [String]
    /// Aviso destacado al pie del paso.
    public var note: String?

    public init(id: String, symbol: String, title: String, text: String, points: [String] = [], note: String? = nil) {
        self.id = id
        self.symbol = symbol
        self.title = title
        self.text = text
        self.points = points
        self.note = note
    }
}

/// Guías de uso del iPhone (scanIT) y del Mac (ReconStudio). Viven aquí, y no en cada app, para que las dos cuenten
/// lo mismo (el código, el enlace, la hoja) y para generar la copia en Markdown (`scanit guide`).
public enum Guide {
    /// Versión de las guías: si cambia mucho, las apps pueden volver a mostrarlas una vez.
    public static let version = 3

    // MARK: - iPhone

    /// - Parameter hasLiDAR: `nil` si no se sabe (la guía vista desde el Mac o en Markdown): explica los dos casos.
    public static func iPhone(hasLiDAR: Bool?) -> [GuideStep] {
        let scale = switch hasLiDAR {
        case true?: "La escala sale sola: ARKit, con el **LiDAR** de tu iPhone, mide cuánto te mueves. Con la **hoja de calibración** bajo la pieza es aún más precisa."
        case false?: "La escala sale sola: ARKit mide cuánto te mueves (aprox. ±1–2 %, tu iPhone va sin LiDAR). Para medidas exactas, pon la pieza sobre la **hoja de calibración** (±0,2 %)."
        case nil: "La escala sale sola: ARKit mide cuánto te mueves (aprox. ±1–2 %; mejor con LiDAR). Para medidas exactas, pon la pieza sobre la **hoja de calibración** (±0,2 %)."
        }
        return [
            GuideStep(
                id: "inicio", symbol: "cube.transparent", title: "Qué vas a hacer",
                text: "Apuntas a la pieza, la rodeas despacio y la app hace las fotos sola. ReconStudio, en el Mac, la convierte en un modelo 3D en milímetros y te deja el STL listo para imprimir.",
                points: [
                    "Ten el Mac con ReconStudio abierto y en la misma Wi‑Fi que el iPhone.",
                    scale,
                    "Unos 3–5 minutos por pieza.",
                ]),
            GuideStep(
                id: "preparar", symbol: "lightbulb", title: "Prepara la pieza y la luz",
                text: "La fotogrametría necesita luz uniforme y una superficie con textura.",
                points: [
                    "Luz difusa: junto a una ventana sin sol directo, o dos lámparas a los lados. Sin flash: se mueve con el teléfono y cada foto sale iluminada distinta (brillos que cambian de sitio).",
                    "Si la app avisa «Poca luz (ISO …)», busca más luz: con ISO alto la textura sale con ruido y cuesta separar la pieza del fondo (no la escanees a la sombra del monitor).",
                    "Si avisa de que la lente está sucia, límpiala con un paño suave: una huella pone un velo en todas las fotos y en la pantalla casi no se nota. El aviso se quita solo.",
                    "Piezas brillantes, negras lisas o transparentes: una capa fina de spray mate (o talco). Desconecta los cables.",
                    "Pon la pieza sobre una mesa que puedas rodear, con espacio libre y fondo despejado.",
                    "Piezas pequeñas o lisas: el modo manual a 48 MP (Ajustes) saca más detalle que la captura guiada (12 MP).",
                    "Para la máxima precisión (±0,2 %), apóyala en la hoja de calibración: Ajustes › Hoja de calibración te guía para imprimirla y medir A–B y C–D con el calibre (una sola vez).",
                ]),
            GuideStep(
                id: "enlace", symbol: "desktopcomputer", title: "Enlaza con el Mac",
                text: "Con el enlace, el Mac recibe cada foto al momento, te dice qué falta y al terminar procesa la pieza solo.",
                points: [
                    "Toca la cápsula del Mac (arriba a la izquierda).",
                    "Escribe el código de 6 dígitos que muestra ReconStudio en «Recepción Wi‑Fi».",
                    "Elige tu Mac en la lista. Queda recordado: la próxima vez se enlaza solo y sin código (el iPhone y el Mac se quedan con una clave propia).",
                    "Si la cápsula dice «Teclea el código», en el Mac se generó uno nuevo: escríbelo otra vez.",
                    "La primera vez iOS pide permiso para la cámara y la red local: acéptalos.",
                ],
                note: "Todo viaja cifrado y solo por tu red local. Sin Mac también puedes escanear y enviar la pieza más tarde."),
            GuideStep(
                id: "apuntar", symbol: "viewfinder", title: "Apunta y empieza",
                text: "Centra la pieza en la mirilla: la app la reconoce y la contornea en azul, ignorando la mesa, la hoja de calibración y lo que haya alrededor.",
                points: [
                    "Si hay varios objetos, toca el que quieres escanear. Si el contorno abraza la hoja entera, acércate un poco: en cuanto la app lee los códigos de la hoja, la separa de la pieza.",
                    "Con la pieza sobre la hoja verás «Hoja de calibración detectada»; si aún no la mediste, tócalo para medirla.",
                    "Toca **Empezar**: la app mide la pieza y fija el enfoque y la exposición para todas las fotos.",
                ]),
            GuideStep(
                id: "rodear", symbol: "circle.dotted.and.circle", title: "Rodea la pieza",
                text: "Alrededor de la pieza aparece una cúpula de puntos. Camina despacio a su alrededor con el teléfono apuntando a ella: cuando la mirilla pasa por un punto y te quedas quieto un instante, la foto se hace sola (vibra y el punto se pone verde).",
                points: [
                    "Sigue la indicación de arriba: «Rodea hacia la derecha», «Sube y mira hacia la pieza», «Más despacio»…",
                    "Primero el anillo bajo, luego el medio y por último el alto. El punto amarillo es el siguiente.",
                    "El mapa de abajo a la izquierda es la cúpula vista desde arriba: tú eres el punto azul; verde lo hecho.",
                    "Si la cúpula sale muy grande o muy pequeña, **pellízcala** sobre la cámara (o usa − / + junto a «Cúpula») hasta que rodee la pieza con un poco de margen: ese tamaño es también el que usa el Mac para aislar la pieza.",
                    "El foco sigue a la pieza: se ajusta al acercarte o alejarte y justo antes de cada foto (la exposición y el color quedan fijos para que todas las fotos casen).",
                    "¿En un escritorio o una mesa contra la pared? Antes de **Empezar** elige **Media vuelta** o **Solo de frente**: fotografías solo lo que tienes delante y, al acabar cada giro, giras la pieza en el sitio hacia tu derecha (media vuelta o un tercio) y tocas **Ya la he girado**. Si está sobre la hoja de calibración, gira la hoja con ella: así la app mide cuánto giraste y la hoja sigue valiendo para la escala.",
                    "La app te dice a qué distancia fotografiar según el tamaño de la pieza (que llene buena parte de la foto) y nunca más cerca de lo que enfoca el iPhone; mide la luz sobre la pieza, no sobre la mesa, y enfoca en ella antes de cada foto.",
                    "Si a mitad de vuelta no llegas a un lado, **No llego** › «No puedo rodear este lado» deja de pedirlo; al terminar, **Girar la pieza y completar** lo fotografía girando la pieza media vuelta desde el mismo sitio.",
                    "**Capas** (arriba) muestra u oculta el contorno, la cúpula y el mapa. ❚❚ pausa el escaneo.",
                ]),
            GuideStep(
                id: "voltear", symbol: "arrow.trianglehead.2.clockwise.rotate.90", title: "La base (opcional)",
                text: "Al completar la cúpula puedes fotografiar también la parte de abajo.",
                points: [
                    "Toca **Voltear**, dale la vuelta a la pieza (retira antes la hoja de calibración), apunta y toca **Seguir**.",
                    "Es una cúpula más pequeña, solo los anillos bajo y medio.",
                ]),
            GuideStep(
                id: "avisos", symbol: "eye", title: "Mira lo que dice el Mac",
                text: "Con el enlace activo, la tarjeta de abajo a la derecha muestra cuántas fotos tiene el Mac, cuánto de la pieza está bien visto y qué falta.",
                points: [
                    "A partir de 12 fotos el Mac hace una vista previa 3D de la pieza, con su textura, y la repite cada pocas fotos.",
                    "Tócala para verla en grande. En «Qué falta», verde es una zona bien vista; rojo, casi sin fotos.",
                ]),
            GuideStep(
                id: "terminar", symbol: "checkmark.circle", title: "Termina (o descarta)",
                text: "**Terminar** cierra el escaneo: el Mac revisa las fotos, reconstruye la pieza, la pone a escala, recorta el entorno y te avisa con el STL listo.",
                points: [
                    "**✕** descarta el escaneo: borra las fotos del iPhone (y las manda a la Papelera del Mac).",
                    "Sin enlace: bandeja (arriba) › elige el escaneo › elige tu Mac, o «Compartir carpeta (AirDrop)».",
                    "Para borrar escaneos del iPhone: bandeja › desliza uno a la izquierda, o «Seleccionar» para varios. La copia del Mac no se toca.",
                    "Piezas difíciles: en Ajustes está el **modo manual**, foto a foto a 48 MP o RAW.",
                ],
                note: "Puedes volver a esta guía con el botón «?» de arriba."),
        ]
    }

    // MARK: - Mac

    public static let mac: [GuideStep] = [
        GuideStep(
            id: "inicio", symbol: "macbook.and.iphone", title: "Cómo encaja todo",
            text: "El iPhone captura. Cuando pulsas «Terminar» en el iPhone, ReconStudio lo hace todo solo: revisa las fotos, reconstruye la pieza, la pone a escala, la aísla del entorno y deja el STL listo. Te avisa con una notificación.",
            points: [
                "Antes de la primera pieza, Archivo › Hoja de calibración… (⇧⌘K) te guía para imprimirla a tamaño real y medirla.",
                "Cualquier escaneo (también uno importado con ⌘I) se procesa con el botón principal de la barra: **Procesar** (⇧⌘P).",
                "La barra lateral lista los escaneos con su estado (procesando, STL listo…). Para quitar uno: ⌘⌫ o clic derecho › Mover a la Papelera (con «Deshacer»).",
            ],
            note: "Vuelve a esta guía cuando quieras: botón «?» de la barra o Ayuda › Guía de ReconStudio (⌘?)."),
        GuideStep(
            id: "recibir", symbol: "wifi", title: "Recibe las fotos del iPhone",
            text: "Abajo en la barra lateral, «Recepción Wi‑Fi» tiene que estar activada: muestra el código de 6 dígitos.",
            points: [
                "En el iPhone: cápsula del Mac › escribe el código › elige este Mac.",
                "El botón ↻ junto al código genera uno nuevo; los iPhone ya enlazados tendrán que teclearlo.",
                "La primera vez macOS pide permiso de red local para ReconStudio: acéptalo.",
                "Sin Wi‑Fi común: manda la carpeta por AirDrop e impórtala (⌘I). También vale una carpeta de fotos sueltas.",
            ],
            note: "El enlace va cifrado y el código nunca viaja por la red. Si en el iPhone se descarta un escaneo, aquí va a la Papelera."),
        GuideStep(
            id: "envivo", symbol: "dot.radiowaves.left.and.right", title: "Sigue la captura en vivo",
            text: "Cuando un iPhone se enlaza aparece en «En vivo»: ves su cámara, la cúpula de puntos y cada foto que llega.",
            points: [
                "Con 12 fotos se hace una vista previa 3D rápida, y se repite cada pocas fotos nuevas.",
                "Las zonas poco vistas se convierten en avisos que le llegan al iPhone.",
            ]),
        GuideStep(
            id: "proceso", symbol: "wand.and.sparkles", title: "El proceso automático",
            text: "Inspector › **Proceso** muestra cada paso con su tiempo: revisar fotos, reconstruir, escala, aislar la pieza, diagnóstico y STL.",
            points: [
                "«Procesar solo al terminar la captura» lo activa o desactiva.",
                "El proceso es automático y no usa ninguna IA ni conexión. Con la pieza ya procesada, puedes pedirle a tu IA que la mejore (ver «Conecta tu IA»).",
                "Debajo están los ajustes de reconstrucción (detalle, máscaras…); «Volver a procesar» lo rehace con ellos.",
                "**Volver a procesar no borra lo que hizo la IA** (ni lo que corregiste tú): la pieza se conserva, recolocada sobre la reconstrucción nueva, y es la que se imprime. Si prefieres la reconstrucción nueva, pulsa «Usar el escaneo nuevo» en el aviso o en la línea de tiempo del panel IA; «Volver aquí…» recupera la de antes.",
                "Las máscaras de la pieza y su volumen dejan fuera la hoja, la mesa, el suelo y lo que haya alrededor.",
                "Con macOS 27, al terminar de reconstruir rehace las siluetas sabiendo ya dónde está la pieza: no se lleva lo que haya detrás del mismo color. La primera vez, el Mac descarga un modelo de Apple (unos 50 MB); sin él usa el método anterior.",
                "En capturas sobre la hoja hechas con una versión anterior del iPhone, el proceso recalcula antes las máscaras de la pieza (las antiguas abrazaban la hoja entera).",
                "Con esas máscaras, al aislar la pieza también quita los trozos de hoja que se quedan pegados a la base: lo que, en la mayoría de las fotos, cae fuera de la silueta de la pieza.",
            ]),
        GuideStep(
            id: "fotos", symbol: "photo.on.rectangle", title: "Revisa las fotos",
            text: "Segmento **Fotos** de la barra.",
            points: [
                "«Analizar y podar» descarta fotos movidas, quemadas o repetidas.",
                "«Máscaras» superpone a cada foto el recorte de la pieza.",
                "«Aislar la pieza» recalcula esas máscaras para que recorten solo la pieza (sin hoja ni mesa), mirando alrededor de la pieza ya reconstruida, y quita al momento de la malla los trozos de hoja pegados a la base. Al volver a procesar se usan también para reconstruir: igual de precisa y más rápido.",
                "Haz clic en una foto para excluirla o volver a incluirla: lo que decidas a mano se respeta.",
                "**Fotos que faltan**: si algo no se ve bien, pulsa «Pedir al iPhone las fotos que faltan» en Diagnóstico (o pídeselo a tu IA). En el iPhone sale cada vista con una imagen de cómo tiene que verse: haz tres fotos de cada una, moviéndote un poco. Se suman a este escaneo y se vuelve a procesar. No importa que la pieza ya no esté donde estaba; para la base, túmbala.",
            ]),
        GuideStep(
            id: "capas", symbol: "square.3.layers.3d", title: "Mira las capas",
            text: "En **Modelo**, los controles flotantes cambian entre textura, forma y cobertura, y muestran u ocultan capas.",
            points: [
                "**Pieza aislada**: el modelo ya recortado, sin mesa ni restos.",
                "**Cámaras** y **Trayectoria ARKit**: desde dónde se hizo cada foto.",
                "**Volumen**: la zona que se conserva; **Cúpula**: los puntos que se fotografiaron.",
                "**Cobertura**: verde lo bien visto; rojo, lo que necesita más fotos.",
            ]),
        GuideStep(
            id: "escala", symbol: "ruler", title: "La escala",
            text: "Inspector › **Escala**. Se usan todas las fuentes que haya y se comparan entre sí.",
            points: [
                "**ARKit**: sale sola con la captura guiada, en cualquier iPhone (aprox. ±1–2 %).",
                "**Hoja de calibración**: escribe A–B y C–D medidos y pulsa «Detectar hoja y calcular escala» (±0,2 %). «Comprobada» es el error real: la escala se recalcula apartando dos marcadores opuestos y se mide con ellos; si sale peor que lo supuesto, la app enseña el comprobado, y un marcador lejos de su sitio delata una hoja que no estaba plana.",
                "**LiDAR** (iPhone Pro) y **Calibre**: dos puntos del modelo y su distancia real.",
                "Sin LiDAR, en el modo manual del iPhone el botón **Estéreo** guarda la profundidad de las dos cámaras traseras: el Mac la usa para comprobar la escala (sale en el registro del proceso), no para escalar, hasta saber cuánto acierta en tu iPhone; con la hoja debajo se ve la diferencia.",
                "En el modo manual, **subir o bajar volumen** también hace la foto (al soltar el botón y con el teléfono ya quieto): útil con TrueDepth, cuando la pantalla mira a la pieza.",
                "**TrueDepth** (cámara frontal de Face ID, cualquier iPhone): profundidad infrarroja, como un LiDAR de cerca. Al completar la cúpula, toca **Seguir con TrueDepth** sin mover la pieza: gira la pantalla hacia ella, a un palmo (15–25 cm), y sigue la voz («acércate», «sube», «sigue rodeando»). Son unas 30 fotos en el mismo escaneo; no hay que juntar nada en el Mac. Merece la pena en piezas oscuras o lisas, o sin la hoja; en una pieza con dibujo y la cúpula completa apenas cambia.",
                "Antes de **Empezar**, la app avisa si la hoja parece impresa a otro tamaño (mídela con regla: todo el escaneo depende de ella) y si la pieza es lisa u oscura. Al acabar, dice qué fotos conviene repetir **antes de mover la pieza**.",
                "Si las fuentes difieren menos de un 0,5 % aparecen en verde: la escala es fiable.",
                "Arriba verás la **precisión estimada** en mm sobre tu pieza (también en el aviso «STL listo» y en el iPhone).",
            ]),
        GuideStep(
            id: "stl", symbol: "printer", title: "Exporta para imprimir",
            text: "Con la pieza procesada, **Exportar para imprimir** es el botón principal de la barra (⌘E): STL o 3MF, con el nombre del escaneo, en milímetros.",
            points: [
                "**Grabar vídeo de demostración** (la cámara del visor, o ⇧⌘D): la pieza girando, o cómo ha evolucionado, en 10, 20 o 30 segundos. Lo ves en bucle antes de guardarlo o compartirlo.",
                "Inspector › Exportar: «Aislar la pieza» y «Apoyar como estaba sobre la hoja» (plana sobre la cama de la impresora). Al cambiarlos, el STL se rehace solo.",
                "«Precisión de la pieza»: reparar la malla, compensar la superficie, ajustar a tus cotas de calibre, enderezar caras planas y agujeros «Ajustar a las siluetas» (compara la pieza con su silueta en cada foto: rellena las abolladuras lisas de las zonas brillantes y mete lo que se sale de la pieza real; activado de serie) y «Pieza de revolución» (latas, botellas, casquillos: quita las abolladuras que deja la fotogrametría en las zonas lisas; en automático solo si la pieza lo es). Se guarda en el escaneo y va en el STL, el 3MF y la estimación.",
                "El proceso automático también deja una copia en la carpeta exports de la sesión («Mostrar el STL»).",
            ]),
        GuideStep(
            id: "diagnostico", symbol: "stethoscope", title: "Diagnóstico y cotas",
            text: "Segmento **Diagnóstico**: huecos, partes sueltas, zonas vistas por pocas cámaras y planos o cilindros detectados.",
            points: [
                "Si conoces medidas de la pieza, añádelas en «Cotas conocidas»: verás cuánto se desvía el escaneo y, con «Ajustar a mis cotas», el STL se corrige con ellas (una cota exterior y un agujero bastan para separar escala e inflado).",
            ]),
        GuideStep(
            id: "referencia", symbol: "checkmark.seal", title: "Comprueba la precisión sin calibre",
            text: "Archivo › **Guardar pieza de referencia para imprimir…**: una placa de 70 × 45 × 12 mm con un agujero Ø10 y un resalte Ø16. Imprímela, escanéala y compárala con su diseño.",
            points: [
                "Píntale puntos y rayas con rotulador por todas las caras: el plástico liso de un solo color casi no tiene textura y la fotogrametría necesita detalles.",
                "Escanéala con la captura guiada, apoyada en la hoja de calibración.",
                "Diagnóstico › Pieza de referencia › **Comparar con el diseño**: largo, ancho, grosor, alto, Ø del agujero, Ø del resalte y distancia entre ejes, con su diferencia.",
                "El resultado incluye el error de tu impresora (≈ 0,1–0,2 mm). Para ver el agujero entero, haz también la pasada con la pieza volteada.",
            ]),
        GuideStep(
            id: "ia", symbol: "sparkles", title: "Conecta tu IA (opcional)",
            text: "Inspector › **IA** › **Conectar una IA…**: copia una línea en el programa que ya uses (Claude, Codex, Gemini u otro que admita servidores MCP). ReconStudio es el servidor: no hay que instalar nada más ni dar claves.",
            points: [
                "Pídele, por ejemplo: «con scanit, mira mi último escaneo y rehaz la pieza con formas exactas; cuando termines dime qué tengo que revisar».",
                "Lo mejor para piezas de caras planas, cilindros y conos: la IA **dibuja la pieza con formas exactas** y medidas con nombre, y la app ajusta esas medidas al contorno de la pieza en todas las fotos, a décimas de milímetro. Los detalles grabados los mide en las fotos, puestas de frente y con regla. En piezas orgánicas, retoca la malla (restos, bultos, huecos).",
                "**En vivo**: con la app abierta ves qué hace, qué foto está mirando y el borrador de la pieza cambiando en el visor.",
                "**Qué revisar**: lo que la IA dio por supuesto, lo que no se ve en las fotos y lo que conviene comprobar en la pieza real. «Ver» lo señala en el visor.",
                "**Medidas de la pieza**: para corregirla, escribe el número bueno y pulsa «Aplicar». Las medidas que pongas tú, la IA no las vuelve a mover.",
                "**Línea de tiempo**: cada cambio, quién lo hizo, por qué y cómo quedó. «Ver cómo ha evolucionado» (o el botón Evolución del visor) la recorre paso a paso, del escaneo a la de ahora, con los borradores del modelo; «Qué cambió» pinta en naranja lo añadido y en azul lo quitado. «Volver aquí…» deshace lo posterior. La malla escaneada no se toca nunca.",
                "**Puede pedirte fotos y medidas**: si algo importante no se ve, le llega el encargo al iPhone; cuando las haces, la IA se entera sola y sigue.",
                "El tamaño depende de la escala: si puedes, mide A–B y C–D de la hoja, o cualquier medida de la pieza, y díselo a la IA.",
            ],
            note: "En «Permisos» decides si puede cambiar la pieza y ver las fotos. Lo que mire se envía al servicio de la IA que uses, con tu cuenta."),
    ]

    // MARK: - Markdown

    /// Las dos guías en Markdown (para el repositorio o para imprimir).
    public static func markdown() -> String {
        var out = "# Cómo se usa scanIT\n\n"
        out += "Guía generada con `scanit guide` a partir de los mismos textos que muestran las apps.\n\n"
        out += section("En el iPhone (scanIT)", iPhone(hasLiDAR: nil))
        out += section("En el Mac (ReconStudio)", mac)
        return out
    }

    private static func section(_ title: String, _ steps: [GuideStep]) -> String {
        var out = "## \(title)\n\n"
        for (i, s) in steps.enumerated() {
            out += "### \(i + 1). \(s.title)\n\n\(s.text)\n\n"
            for p in s.points { out += "- \(p)\n" }
            if !s.points.isEmpty { out += "\n" }
            if let note = s.note { out += "> \(note)\n\n" }
        }
        return out
    }
}
