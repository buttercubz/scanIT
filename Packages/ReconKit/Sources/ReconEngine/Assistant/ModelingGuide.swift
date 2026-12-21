import Foundation

extension AssistantToolbox {
    /// What an LLM (any one) needs to know to write an exact model. Served by `modeling_guide`.
    public static let modelingGuide = #"""
    # Rebuild the part with exact shapes

    The scanned mesh has dents and rounded edges. Here you describe the part with named shapes and dimensions, and scanIT fits those dimensions to the photos (real outline, to tenths of a mm). The goal is a part that a person can touch up by changing a number: use parameters with clear names and `note`.

    ## Working order
    1. Look at the part: get_part_photos (cutout) from several sides and view_part. Decide which shapes it is made of. If it is organic, don't go this way.
    2. Measure the scan: section_part at several heights and in all three planes (gives polygons and circles in mm) and find_defects (faces P*, cylinders C*).
    3. build_model with the BIG shapes and approximate values (±3–5 mm is enough). Read the M* areas.
    4. fit_model with params []. Repeat 3–4 (edit_model) until the typical error drops below that of the scanned mesh and the remaining M* areas are explained (a missing piece of the shape, a bad mask).
    5. DETAILS, measuring them in the photos and not from memory: face_photo for each face, normal and with relief true (lines, grooves, lettering; the ruler gives the coordinates), zoom_photo for small things, locate_points to place points in 3D. Add them with edit_model. Interior details don't show in the outline: give them fixed values ("fit": false).
    6. Check each face with face_photo edges true: the model lines must fall on those of the photo. Correct until they match.
    7. With the draft (mesh "draft"): inspect_topology (closed, in one piece, walls) and compare_with_depth. Then apply_model and report_findings.

    ## The model (JSON, millimeters)
    {"name": "…", "frame": {…}, "params": {…}, "parts": […]}
    - frame: the part's own system inside the STL: {"origin": [x, y, z], "yaw": degrees, "pitch": …, "roll": …}. Turn with yaw until the faces are parallel to the axes: everything is much easier. The part rests on the sheet: pitch and roll are usually 0 (fixed).
    - params: "width": {"value": 40, "sigma": 3, "min": 30, "max": 50, "fit": true, "note": "body width"} or a bare number. sigma = how far off you may be. fit false = a sure measurement (the user gave it to you) or one that doesn't show in the outline.
    - Any number can be a quoted expression with parameters: "width/2 - chamfer", "top-0.5", with + − * / ^ ( ) and sqrt abs sin cos tan (degrees) min max pi.
    - Don't give double freedom: since the part already moves as a whole, leave a fixed reference on each axis (e.g. the base at z = 0 and the part centered: "width/2" and "-width/2") and fit the rest.
    - Write details RELATIVE TO DIMENSIONS ("top - 12", "back + 8"), not with bare numbers: that way they follow the part when it is fitted.
    - parts are applied IN ORDER. Overlap joined parts by ~1 mm: butted together they may end up separate. Common fields: id, op ("add" by default, "cut", "intersect"), blend (radius of the fillet with what came before; "chamfer": true for a chamfer), round (rounding of its edges), frame (own rotation), mirror ("y" or {"axis": "y", "at": 3}), repeat, assumed (true if not visible in the photos), note.

    ## Shapes
    - box: center, size, round.
    - sphere: center, r.
    - cylinder: from, to, r, r2 (cone if r2 ≠ r), round.
    - prism: plane (xy, xz, yz), range [n0, n1] along the normal, profile, round (end edges), taper {"scale": [su, sv], "shift": [du, dv], "center": [u, v]} (far end relative to the near one). The most useful shape.
    - revolve: axis (x, y, z), center, closed outline [[radius, height], …], with smooth if it has curves. Bottles, bushings, knobs.
    - hull: loops [{"plane": "yz", "at": 20, "profile": …}, …]: joins convex sections (rect, circle, polygon) with a straight skin: octagon-to-circle cones, transitions.
    - engrave / emboss: sinks or raises a drawing on the existing surface: plane, profile, depth (mm) and range [n0, n1] to choose the side (e.g. plane "xz", range [0, 50] = only the +y face). For lines, logos, text and grilles (with repeat, in the plane of the drawing).
    - group: its own parts, to subtract or repeat a set.
    profile (one): polygon [[u, v], …] with round (corner radius) · rect [cu, cv, width, height] with round and angle · circle [cu, cv, r] · slot [u0, v0, u1, v1, width] · path [[u, v], …] or paths [[…], …] with width (and closed) · text with at [u, v], height (capitals), angle, font and flip (true if read from the negative side of the normal: otherwise it comes out mirrored).
    CURVES (polygon, path and the outline of revolve): "smooth" says which points are passed smoothly instead of as a corner: true (all) or their positions from 0. Corner, smooth, corner = the arc through the three points; points taken from a circle = the circle; the rest, a free curve. E.g. a lever: {"polygon": [[0, 0], [60, 4], [84, 14], [60, 16], [0, 12]], "smooth": [1, 2, 3]}. Put few points (one every 20–40° of turn): section_part gives them already chosen (CURVE). Their numbers can be parameters, and fit_model moves them. A corner with its own radius between two straight sides: [u, v, r]. Neither combines with round of the profile.
    repeat: {"count": [5], "step": [[3, 0, 0]]} · grid {"count": [9, 9], "step": [[1.6, 0, 0], [0.8, 1.39, 0]], "max_radius": 7} (centered) · in a circle {"count": [6], "polar": "z", "center": [0, 0, 0]}.
    u and v are the plane's axes: xy → (x, y), normal z; xz → (x, z), normal y; yz → (y, z), normal x.

    ## Example
    {"name": "Bracket",
     "frame": {"origin": [0, 0, 0], "yaw": 32},
     "params": {
      "length": {"value": 60, "sigma": 3}, "width": {"value": 30, "sigma": 3}, "height": {"value": 12, "sigma": 2},
      "bore": {"value": 8, "fit": false, "note": "Ø measured with calipers by the user"}},
     "parts": [
      {"id": "base", "shape": "prism", "plane": "xy", "range": [0, "height"], "round": 0.6, "profile": {"rect": [0, 0, "length", "width"], "round": 4}},
      {"id": "tower", "shape": "cylinder", "from": [0, 0, 0], "to": [0, 0, "height+15"], "r": 9, "blend": 2},
      {"id": "hole", "op": "cut", "shape": "cylinder", "from": [0, 0, -1], "to": [0, 0, "height+20"], "r": "bore/2"},
      {"id": "screws", "op": "cut", "shape": "cylinder", "from": ["length/2-6", 0, -1], "to": ["length/2-6", 0, 50], "r": 2.2, "mirror": "x"},
      {"id": "mark", "shape": "engrave", "plane": "xz", "range": [0, 50], "depth": 0.5, "profile": {"path": [[-20, 3], [20, 3]], "width": 0.8}},
      {"id": "label", "shape": "engrave", "plane": "xz", "range": [-50, 0], "depth": 0.4, "profile": {"text": "A-12", "at": [-10, 4], "height": 5, "flip": false}}]}

    ## Accuracy
    - Don't chase hundredths: with the outline at 0.2–0.3 mm and the details in place, the part is good. What matters is that it has its shapes, that it can be printed and that a person can correct it quickly.
    - The height of the base is set by the sheet: fit_model rests the lowest point on it. Near the table the outline is unreliable, don't adjust it by hand by looking at the shadow.
    - Holes or lines with less than 0.8 mm of wall between them don't print: separate them and say so.
    - The distances between shapes come from the photos (±0.1–0.3 mm); the absolute size, from the scale. If the sheet wasn't measured with a ruler it can be off by several %: ask the user for A–B and C–D, or any measurement of the part, and use set_scale.
    - Don't make things up: what isn't visible in any photo (the base, the bottom of a hole) gets "assumed": true and you tell the user.
    - An M* area marked "missing" that many photos see is usually a piece you haven't modeled; "in excess", an edge that is too sharp or a piece that is too big.
    """#
}
