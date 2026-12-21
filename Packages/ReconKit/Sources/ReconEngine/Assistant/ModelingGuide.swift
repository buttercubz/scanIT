import Foundation

extension AssistantToolbox {
    /// Lo que necesita saber un LLM (cualquiera) para escribir un modelo exacto. Va por `modeling_guide`.
    public static let modelingGuide = #"""
    # Rehacer la pieza con formas exactas

    La malla escaneada tiene abolladuras y aristas redondeadas. Aquí describes la pieza con formas y medidas con nombre, y scanIT ajusta esas medidas a las fotos (contorno real, a décimas de mm). El objetivo es una pieza que una persona pueda retocar cambiando un número: usa parámetros con nombres claros y `note`.

    ## Orden de trabajo
    1. Mira la pieza: get_part_photos (cutout) desde varios lados y view_part. Decide de qué formas está hecha. Si es orgánica, no sigas por aquí.
    2. Mide el escaneo: section_part a varias alturas y en los tres planos (da polígonos y círculos en mm) y find_defects (caras P*, cilindros C*).
    3. build_model con las formas GRANDES y valores aproximados (basta con ±3–5 mm). Lee las zonas M*.
    4. fit_model con params []. Repite 3–4 (edit_model) hasta que el error típico baje del de la malla escaneada y las zonas M* que queden estén explicadas (una parte que falta, una máscara mala).
    5. DETALLES, midiéndolos en las fotos y no de memoria: face_photo por cada cara, normal y con relief true (líneas, ranuras, letras; la regla da las coordenadas), zoom_photo para lo pequeño, locate_points para situar puntos en 3D. Añádelos con edit_model. Los detalles interiores no salen en el contorno: ponles valores fijos ("fit": false).
    6. Comprueba cada cara con face_photo edges true: las líneas del modelo tienen que caer sobre las de la foto. Corrige hasta que coincidan.
    7. Con el borrador (mesh "draft"): inspect_topology (cerrada, de una pieza, paredes) y compare_with_depth. Después apply_model y report_findings.

    ## El modelo (JSON, milímetros)
    {"name": "…", "frame": {…}, "params": {…}, "parts": […]}
    - frame: sistema propio de la pieza dentro del STL: {"origin": [x, y, z], "yaw": grados, "pitch": …, "roll": …}. Gira con yaw hasta que las caras queden paralelas a los ejes: todo es mucho más fácil. La pieza está apoyada en la hoja: pitch y roll suelen ser 0 (fijos).
    - params: "ancho": {"value": 40, "sigma": 3, "min": 30, "max": 50, "fit": true, "note": "ancho del cuerpo"} o un número suelto. sigma = cuánto puedes haberte equivocado. fit false = medida segura (te la dio el usuario) o que no sale en el contorno.
    - Cualquier número puede ser una expresión entre comillas con parámetros: "ancho/2 - chaflan", "techo-0.5", con + − * / ^ ( ) y sqrt abs sin cos tan (grados) min max pi.
    - No des libertad doble: como la pieza ya se mueve entera, deja una referencia fija en cada eje (p. ej. la base en z = 0 y la pieza centrada: "ancho/2" y "-ancho/2") y ajusta el resto.
    - Escribe los detalles RESPECTO A MEDIDAS ("techo - 12", "atras + 8"), no con números sueltos: así siguen a la pieza cuando se ajusta.
    - parts se aplican EN ORDEN. Solapa ~1 mm las partes que se unen: a tope pueden quedar separadas. Campos comunes: id, op ("add" por defecto, "cut", "intersect"), blend (radio del empalme con lo anterior; "chamfer": true para chaflán), round (redondeo de sus aristas), frame (giro propio), mirror ("y" o {"axis": "y", "at": 3}), repeat, assumed (true si no se ve en las fotos), note.

    ## Formas
    - box: center, size, round.
    - sphere: center, r.
    - cylinder: from, to, r, r2 (cono si r2 ≠ r), round.
    - prism: plane (xy, xz, yz), range [n0, n1] en la normal, profile, round (aristas de los extremos), taper {"scale": [su, sv], "shift": [du, dv], "center": [u, v]} (extremo final respecto al inicial). La forma más útil.
    - revolve: axis (x, y, z), center, outline [[radio, altura], …] cerrado. Botellas, casquillos, pomos.
    - hull: loops [{"plane": "yz", "at": 20, "profile": …}, …]: une secciones convexas (rect, circle, polygon) con una piel recta: conos de octógono a círculo, transiciones.
    - engrave / emboss: hunde o levanta un dibujo sobre la superficie que ya hay: plane, profile, depth (mm) y range [n0, n1] para elegir el lado (p. ej. plane "xz", range [0, 50] = solo la cara de +y). Para líneas, logotipos, texto y rejillas (con repeat, en el plano del dibujo).
    - group: parts propias, para restar o repetir un conjunto.
    profile (uno): polygon [[u, v], …] con round (radio de esquinas) · rect [cu, cv, ancho, alto] con round y angle · circle [cu, cv, r] · slot [u0, v0, u1, v1, ancho] · path [[u, v], …] o paths [[…], …] con width (y closed) · text con at [u, v], height (mayúsculas), angle, font y flip (true si se lee desde el lado negativo de la normal: si no, sale en espejo).
    repeat: {"count": [5], "step": [[3, 0, 0]]} · rejilla {"count": [9, 9], "step": [[1.6, 0, 0], [0.8, 1.39, 0]], "max_radius": 7} (centrada) · en círculo {"count": [6], "polar": "z", "center": [0, 0, 0]}.
    u y v son los ejes del plano: xy → (x, y), normal z; xz → (x, z), normal y; yz → (y, z), normal x.

    ## Ejemplo
    {"name": "Soporte",
     "frame": {"origin": [0, 0, 0], "yaw": 32},
     "params": {
      "largo": {"value": 60, "sigma": 3}, "ancho": {"value": 30, "sigma": 3}, "alto": {"value": 12, "sigma": 2},
      "taladro": {"value": 8, "fit": false, "note": "Ø medido con calibre por el usuario"}},
     "parts": [
      {"id": "base", "shape": "prism", "plane": "xy", "range": [0, "alto"], "round": 0.6, "profile": {"rect": [0, 0, "largo", "ancho"], "round": 4}},
      {"id": "torre", "shape": "cylinder", "from": [0, 0, 0], "to": [0, 0, "alto+15"], "r": 9, "blend": 2},
      {"id": "agujero", "op": "cut", "shape": "cylinder", "from": [0, 0, -1], "to": [0, 0, "alto+20"], "r": "taladro/2"},
      {"id": "tornillos", "op": "cut", "shape": "cylinder", "from": ["largo/2-6", 0, -1], "to": ["largo/2-6", 0, 50], "r": 2.2, "mirror": "x"},
      {"id": "marca", "shape": "engrave", "plane": "xz", "range": [0, 50], "depth": 0.5, "profile": {"path": [[-20, 3], [20, 3]], "width": 0.8}},
      {"id": "rótulo", "shape": "engrave", "plane": "xz", "range": [-50, 0], "depth": 0.4, "profile": {"text": "A-12", "at": [-10, 4], "height": 5, "flip": false}}]}

    ## Precisión
    - No persigas centésimas: con el contorno a 0,2–0,3 mm y los detalles en su sitio, la pieza está bien. Lo que importa es que tenga sus formas, que se pueda imprimir y que una persona la corrija rápido.
    - La altura de la base la pone la hoja: fit_model apoya en ella el punto más bajo. Junto a la mesa el contorno no es fiable, no la ajustes a mano mirando la sombra.
    - Agujeros o líneas con menos de 0,8 mm de pared entre ellos no se imprimen: sepáralos y dilo.
    - Las distancias entre formas salen de las fotos (±0,1–0,3 mm); el tamaño absoluto, de la escala. Si la hoja no se midió con regla puede estar mal varios %: pide al usuario A–B y C–D, o una medida cualquiera de la pieza, y usa set_scale.
    - No inventes: lo que no se ve en ninguna foto (la base, el fondo de un agujero) va con "assumed": true y se lo dices al usuario.
    - Una zona M* «le faltan» que ven muchas fotos suele ser una parte que no has modelado; «le sobran», una arista demasiado viva o una parte demasiado grande.
    """#
}
