import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Modelo de formas exactas")
struct ShapeModelTests {
    static func signedVolume(_ m: TriangleMesh) -> Double {
        (0..<m.triangleCount).reduce(0) { s, t in
            let (a, b, c) = m.triangle(t)
            return s + simd_dot(SIMD3<Double>(a), simd_cross(SIMD3<Double>(b), SIMD3<Double>(c))) / 6
        }
    }

    func model(_ json: String) throws -> ShapeModel { try ShapeModel.parse(Data(json.utf8)) }

    @Test("Expresiones con parámetros, precedencia y errores que se entienden")
    func expressions() throws {
        let p = ["ancho": 40.0, "ch": 3.0]
        #expect(try ShapeExpression.evaluate("ancho/2 - ch*2", parameters: p) == 14)
        #expect(try ShapeExpression.evaluate("-ch^2 + max(1, ch)", parameters: p) == -6)
        #expect(abs(try ShapeExpression.evaluate("ancho*cos(60)", parameters: p) - 20) < 1e-9)
        #expect(ShapeNumber.expression("ancho/2 - min(ch, x1)").names == ["ancho", "ch", "x1"])
        #expect(throws: ShapeError.self) { try ShapeExpression.evaluate("ancho +", parameters: p) }
        let e = #expect(throws: ShapeError.self) { try ShapeExpression.evaluate("alto*2", parameters: p) }
        #expect(e?.message.contains("alto") == true && e?.message.contains("ancho") == true)
    }

    @Test("Las distancias son exactas en cajas, conos, prismas y piezas de revolución")
    func distances() throws {
        let s = try ShapeSolid(model(#"{"parts":[{"shape":"box","center":[0,0,5],"size":[20,10,10]}]}"#))
        #expect(abs(s.value([0, 0, 5]) + 5) < 1e-9)
        #expect(abs(s.value([13, 0, 5]) - 3) < 1e-9)
        #expect(abs(s.value([13, 9, 5]) - 5) < 1e-9)
        let prism = try ShapeSolid(model(#"{"params":{"r":2},"parts":[{"shape":"prism","plane":"xz","range":[-5,5],"profile":{"polygon":[[0,0],[10,0],[10,10],[0,10]],"round":"r"}}]}"#))
        #expect(abs(prism.value([5, 0, 5]) + 5) < 1e-9)
        #expect(abs(prism.value([0, 0, 0]) - (2 * 2.0.squareRoot() - 2)) < 1e-9) // esquina redondeada
        let cone = try ShapeSolid(model(#"{"parts":[{"shape":"cylinder","from":[0,0,0],"to":[0,0,10],"r":5,"r2":3}]}"#))
        #expect(abs(cone.value([0, 0, -2]) - 2) < 1e-9)
        #expect(cone.value([4.5, 0, 9]) > 0 && cone.value([4.5, 0, 1]) < 0)
        let turned = try ShapeSolid(model(#"{"parts":[{"shape":"revolve","outline":[[0,0],[8,0],[8,20],[0,20]]}]}"#))
        #expect(abs(turned.value([0, 0, 10]) + 8) < 1e-9) // el eje no es superficie
        #expect(abs(turned.value([10, 0, 10]) - 2) < 1e-9)
    }

    @Test("La malla sale cerrada, con las medidas y el volumen exactos y las aristas vivas")
    func meshing() throws {
        let m = try model(#"""
        {"params":{"w":{"value":40,"note":"ancho"}},
         "parts":[{"shape":"box","center":[0,0,10],"size":["w",30,20]},
                  {"op":"cut","shape":"cylinder","from":[0,0,-1],"to":[0,0,21],"r":6}]}
        """#)
        let mesh = try ShapeMesher.mesh(ShapeSolid(m), options: .init(cell: 1))
        let a = MeshAnalyzer.analyze(mesh)
        #expect(a.isWatertight && a.components.count == 1 && a.nonManifoldEdges == 0)
        let exact = 40.0 * 30 * 20 - .pi * 36 * 20
        #expect(abs(a.volume! - exact) < exact * 0.002)
        // Con signo: las caras miran hacia fuera (del revés, el visor enseña el interior y el laminador se confunde).
        #expect(abs(Self.signedVolume(mesh) - exact) < exact * 0.002)
        let size = a.boundsMax.simd - a.boundsMin.simd
        #expect(simd_distance(size, [40, 30, 20]) < 0.02)
        // Un agujero pasante y pocas caras: lo plano no necesita miles de triángulos.
        #expect(a.weldedVertexCount - a.triangleCount / 2 == 0)
        #expect(a.triangleCount < 4000)
        // Las esquinas llegan a su sitio.
        #expect(mesh.positions.contains { simd_distance(SIMD3<Double>($0), [20, 15, 20]) < 0.02 })
    }

    @Test("Grabar, repetir, espejo, empalme, sección a sección y texto")
    func features() throws {
        let m = try model(#"""
        {"frame":{"origin":[3,-2,1],"yaw":30},
         "parts":[
          {"id":"cuerpo","shape":"hull","loops":[{"plane":"yz","at":-20,"profile":{"rect":[0,20,24,24]}},{"plane":"yz","at":20,"profile":{"circle":[0,20,8]}}]},
          {"id":"mango","shape":"box","center":[-8,0,6],"size":[16,14,16],"round":2,"blend":1},
          {"id":"rejilla","op":"cut","shape":"cylinder","from":[-21,0,20],"to":[-18,0,20],"r":0.7,"repeat":{"count":[5,5],"step":[[0,2.4,0],[0,1.2,2.1]],"max_radius":5}},
          {"id":"línea","shape":"engrave","plane":"xz","range":[0,30],"depth":0.5,"mirror":"y","profile":{"path":[[-14,3],[-4,3],[-2,6]],"width":0.9}},
          {"id":"letras","shape":"emboss","plane":"xy","range":[25,60],"depth":0.6,"profile":{"text":"AB","at":[-16,-3],"height":6}}
         ]}
        """#)
        let solid = try ShapeSolid(m)
        // Grabado a los dos lados, 0,5 mm hacia dentro de la cara del mango (y = ±7 en el sistema del modelo).
        #expect(solid.value(solid.world([-8, 6.8, 3])) > 0)
        #expect(solid.value(solid.world([-8, -6.8, 3])) > 0)
        #expect(solid.value(solid.world([-8, 6.3, 3])) < 0)
        #expect(solid.value(solid.world([-8, 6.8, 1])) < 0)
        // Hueco central de la rejilla y macizo entre huecos.
        #expect(solid.value(solid.world([-19, 0, 20])) > 0)
        #expect(solid.value(solid.world([-19, 1.2, 20])) < 0)
        let mesh = try ShapeMesher.mesh(solid, options: .init(cell: 0.45))
        let a = MeshAnalyzer.analyze(mesh)
        #expect(Self.signedVolume(mesh) > 0)
        #expect(a.isWatertight && a.nonManifoldEdges == 0 && a.components.count == 1, "bordes \(a.boundaryEdges), no-manifold \(a.nonManifoldEdges), trozos \(a.components.map(\.triangleCount))")
    }

    @Test("Una rejilla grabada se repite sobre la superficie, y la copia de cada hilo da lo mismo")
    func engravedGrille() throws {
        let m = try model(#"""
        {"parts":[{"id":"placa","shape":"box","center":[0,0,2],"size":[30,30,4]},
                  {"id":"rejilla","shape":"engrave","plane":"xy","range":[2,10],"depth":1,"profile":{"circle":[0,0,1.2]},
                   "repeat":{"count":[5,5],"step":[[4,0,0],[0,4,0]]}}]}
        """#)
        let solid = try ShapeSolid(m), copy = solid.independent()
        for x in [-8.0, -4, 0, 4, 8] {
            #expect(solid.value([x, 0, 3.5]) > 0 && solid.value([x, 8, 3.5]) > 0, "hoyo en \(x)")
            #expect(solid.value([x, 0, 2.8]) < 0 && solid.value([x + 2, 0, 3.5]) < 0)
            #expect(copy.value([x, 1.1, 3.4]) == solid.value([x, 1.1, 3.4]))
        }
        let mesh = try ShapeMesher.mesh(solid, options: .init(cell: 0.4)), a = MeshAnalyzer.analyze(mesh)
        #expect(a.isWatertight && a.components.count == 1)
        #expect(abs(Self.signedVolume(mesh) - (3600 - 25 * .pi * 1.44)) < 12)
    }

    @Test("Un error dice en qué parte del modelo está")
    func errors() throws {
        let bad = try model(#"{"parts":[{"shape":"box","center":[0,0,0],"size":[1,1,1]},{"id":"tapa","op":"cut","shape":"cylinder","from":[0,0,0],"to":[0,0,"alto"],"r":1}]}"#)
        let e = #expect(throws: ShapeError.self) { try ShapeSolid(bad) }
        #expect(e?.message.contains("tapa") == true && e?.message.contains("alto") == true)
        let missing = #expect(throws: ShapeError.self) { try model(#"{"parts":[{"id":"x"}]}"#) }
        #expect(missing?.message.contains("shape") == true)
    }
}
