import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Manifesto DASH do CDN, no subconjunto que a operadora entrega:
/// SegmentTemplate com $Time$, janela dinamica, uma Representacao por qualidade.
public struct MPD {

    public struct Representacao: Equatable {
        public let id: String
        public let bandwidth: Int
        public let largura: Int?
        public let altura: Int?
        public let tipo: String          // video | audio | text
        public var rotulo: String {
            if let h = altura { return "\(h)p" }
            return tipo == "audio" ? "audio" : id
        }
    }

    public let tipo: String                // dynamic | static
    public let duracao: Double?
    public let janelaAtras: Double?        // timeShiftBufferDepth
    public let atualizaCada: Double
    public let baseURL: URL?
    public let template: String?
    public let timescale: Int
    public let representacoes: [Representacao]
    public let segmentos: [(t: Int, d: Double)]

    public static func parse(_ xml: Data) throws -> MPD {
        let doc = try XMLDocument(data: xml, options: [])
        let raiz = doc.rootElement()
        let tipo = raiz?.attribute(forName: "type")?.stringValue ?? "dynamic"

        let base = try doc.nodes(forXPath: "//*[local-name()='BaseURL']").first?.stringValue
        let tmpl = try doc.nodes(forXPath: "//*[local-name()='SegmentTemplate']").first as? XMLElement
        let media = tmpl?.attribute(forName: "media")?.stringValue
        let escala = Int(tmpl?.attribute(forName: "timescale")?.stringValue ?? "10000000") ?? 10_000_000

        var segs: [(Int, Double)] = []
        for n in try doc.nodes(forXPath: "//*[local-name()='S']") as? [XMLElement] ?? [] {
            let t = Int(n.attribute(forName: "t")?.stringValue ?? "0") ?? 0
            let d = Double(n.attribute(forName: "d")?.stringValue ?? "0") ?? 0
            segs.append((t: t, d: d / Double(escala)))
        }

        var reps: [Representacao] = []
        for r in try doc.nodes(forXPath: "//*[local-name()='Representation']") as? [XMLElement] ?? [] {
            let id = r.attribute(forName: "id")?.stringValue ?? ""
            let bw = Int(r.attribute(forName: "bandwidth")?.stringValue ?? "0") ?? 0
            let w = Int(r.attribute(forName: "width")?.stringValue ?? "")
            let h = Int(r.attribute(forName: "height")?.stringValue ?? "")
            let pai = r.parent as? XMLElement
            var t = pai?.attribute(forName: "contentType")?.stringValue ?? ""
            if t.isEmpty {
                let mime = pai?.attribute(forName: "mimeType")?.stringValue ?? ""
                t = mime.contains("audio") ? "audio" : (mime.contains("text") ? "text" : "video")
            }
            reps.append(Representacao(id: id, bandwidth: bw, largura: w, altura: h, tipo: t))
        }

        return MPD(tipo: tipo,
                   duracao: duracaoIso(raiz?.attribute(forName: "mediaPresentationDuration")?.stringValue),
                   janelaAtras: duracaoIso(raiz?.attribute(forName: "timeShiftBufferDepth")?.stringValue),
                   atualizaCada: duracaoIso(raiz?.attribute(forName: "minimumUpdatePeriod")?.stringValue) ?? 3,
                   baseURL: base.flatMap { URL(string: $0) },
                   template: media,
                   timescale: escala,
                   representacoes: reps,
                   segmentos: segs)
    }

    /// "PT2M0.120S" -> 120.12
    public static func duracaoIso(_ s: String?) -> Double? {
        guard let s = s, s.hasPrefix("PT") else { return nil }
        var total = 0.0, num = ""
        for c in s.dropFirst(2) {
            if c.isNumber || c == "." { num.append(c); continue }
            guard let v = Double(num) else { num = ""; continue }
            switch c {
            case "H": total += v * 3600
            case "M": total += v * 60
            case "S": total += v
            default: break
            }
            num = ""
        }
        return total
    }

    public func urlFragmento(_ rep: Representacao, t: Int) -> URL? {
        guard let base = baseURL, let tmpl = template else { return nil }
        let caminho = tmpl
            .replacingOccurrences(of: "$RepresentationID$", with: rep.id)
            .replacingOccurrences(of: "$Bandwidth$", with: String(rep.bandwidth))
            .replacingOccurrences(of: "$Time$", with: String(t))
        if let u = URL(string: caminho, relativeTo: base) { return u.absoluteURL }
        return URL(string: base.absoluteString + caminho)
    }

    public var videos: [Representacao] { representacoes.filter { $0.tipo == "video" } }
    public var audios: [Representacao] { representacoes.filter { $0.tipo == "audio" } }

    public var melhorVideo: Representacao? {
        videos.max { ($0.altura ?? 0, $0.bandwidth) < ($1.altura ?? 0, $1.bandwidth) }
    }

    /// Maior segmento conhecido (a borda do ao vivo sai daqui).
    public var ultimoTempo: Int? { segmentos.last?.t }
    public var duracaoSegmento: Double {
        segmentos.isEmpty ? 6 : (segmentos.map { $0.d }.reduce(0, +) / Double(segmentos.count))
    }
}
