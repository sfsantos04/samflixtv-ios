import SwiftUI
import AVKit

@main
struct SamflixTVApp: App {
    @StateObject private var sessao = Sessao()

    var body: some Scene {
        WindowGroup {
            Conteudo()
                .environmentObject(sessao)
                .preferredColorScheme(.dark)
                .statusBarHidden()
        }
    }
}

/// Estado da aplicacao: servidor, lista de canais e motor de video.
@MainActor
final class Sessao: ObservableObject {
    @Published var canais: [Canal] = []
    @Published var carregando = false
    @Published var erro: String?
    @Published var atual: Canal?

    /// Endereco do container Samflix na rede. Editavel na tela inicial.
    @Published var bridgeTexto: String {
        didSet {
            UserDefaults.standard.set(bridgeTexto, forKey: "bridge")
            if let u = URL(string: bridgeTexto) { motor.trocarBridge(u) }
        }
    }

    let motor: MotorPlayer

    init() {
        let texto = UserDefaults.standard.string(forKey: "bridge") ?? "http://192.168.1.0:8803"
        bridgeTexto = texto
        let url = URL(string: texto) ?? URL(string: "http://192.168.1.0:8803")!
        motor = MotorPlayer(bridge: url)
    }

    var bridge: URL { URL(string: bridgeTexto) ?? URL(string: "http://192.168.1.0:8803")! }

    func carregar() async {
        carregando = true
        defer { carregando = false }
        do {
            let url = bridge.appendingPathComponent("api/channels")
            let (d, r) = try await URLSession.shared.data(from: url)
            guard let h = r as? HTTPURLResponse, h.statusCode == 200 else {
                throw NSError(domain: "app", code: 1, userInfo: [NSLocalizedDescriptionKey: "servidor respondeu \((r as? HTTPURLResponse)?.statusCode ?? 0)"])
            }
            struct Resposta: Decodable { let canais: [Canal] }
            canais = try JSONDecoder().decode(Resposta.self, from: d).canais
        } catch let DecodingError.keyNotFound(chave, ctx) {
            erro = "campo \(chave.stringValue) ausente em \(ctx.codingPath.map { $0.stringValue }.joined(separator: "."))"
        } catch let DecodingError.typeMismatch(_, ctx) {
            erro = "tipo errado em \(ctx.codingPath.map { $0.stringValue }.joined(separator: "."))"
        } catch {
            erro = error.localizedDescription
        }
    }

    func abrir(_ c: Canal) {
        // o motor e disparado pelo .task da tela (id = pid): um caminho so
        atual = c
    }
}

struct Canal: Identifiable, Decodable, Hashable {
    let n: Int
    let pid: String
    let nome: String
    let logo: String?
    var id: String { pid }

    enum CodingKeys: String, CodingKey { case n, pid, nome, logo }
}

struct Conteudo: View {
    @EnvironmentObject var sessao: Sessao

    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.06, blue: 0.09).ignoresSafeArea()
            if let canal = sessao.atual {
                TelaPlayer(canal: canal)
            } else {
                Grade()
            }
        }
        .task { if sessao.canais.isEmpty { await sessao.carregar() } }
    }
}

struct Grade: View {
    @EnvironmentObject var sessao: Sessao
    @State private var servidor = ""
    private let colunas = [GridItem(.adaptive(minimum: 150), spacing: 18)]

    private func conectar() {
        let t = servidor.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { sessao.bridgeTexto = t }
        Task { await sessao.carregar() }
    }

    var body: some View {
        ScrollView {
            HStack(spacing: 14) {
                Text("SAMFLIX").font(.system(size: 26, weight: .heavy)).foregroundColor(.white)
                Text("TV").font(.system(size: 26, weight: .heavy)).foregroundColor(Color(red: 1, green: 0.18, blue: 0.33))
                Spacer()
                if sessao.carregando { ProgressView().tint(.white) }
            }
            .padding(.horizontal, 28).padding(.top, 18)

            HStack(spacing: 10) {
                Text("servidor").font(.system(size: 12)).foregroundColor(.white.opacity(0.5))
                TextField("http://192.168.1.43:8803", text: $servidor)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
                    .onSubmit { conectar() }
                Button("conectar") { conectar() }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 1, green: 0.18, blue: 0.33))
            }
            .padding(.horizontal, 28).padding(.top, 6)

            if let e = sessao.erro {
                Text("sem conexao com o servidor: \(e)")
                    .font(.system(size: 15)).foregroundColor(.orange)
                    .padding(.top, 8)
            }

            LazyVGrid(columns: colunas, spacing: 18) {
                ForEach(sessao.canais) { c in
                    Button { sessao.abrir(c) } label: { Cartao(canal: c) }
                        .buttonStyle(.plain)
                }
            }
            .padding(28)
        }
    }
}

struct Cartao: View {
    let canal: Canal
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.10, green: 0.14, blue: 0.20))
                if let l = canal.logo, let u = URL(string: l) {
                    AsyncImage(url: u) { img in
                        img.resizable().scaledToFit().padding(10)
                    } placeholder: { Color.clear }
                }
                Text("\(canal.n)").font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(7)
            }
            .frame(height: 96)
            Text(canal.nome).font(.system(size: 13)).foregroundColor(.white.opacity(0.75))
                .lineLimit(1)
        }
    }
}

struct TelaPlayer: View {
    @EnvironmentObject var sessao: Sessao
    let canal: Canal

    var body: some View {
        ZStack(alignment: .topLeading) {
            VideoSuperficie(player: sessao.motor.player).ignoresSafeArea()
                .task(id: canal.pid) { await sessao.motor.tocar(canal.pid) }
                .onDisappear { sessao.motor.fechar("saiu da tela") }
            VStack(alignment: .leading, spacing: 4) {
                Text(canal.nome).font(.system(size: 15, weight: .semibold))
                Text(sessao.motor.estado + "  ·  " + sessao.motor.qualidade +
                     "  ·  pedidos ao player: \(sessao.motor.pedidosAoPlayer)")
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.7))
                if let e = sessao.motor.erro {
                    Text(e).font(.system(size: 12)).foregroundColor(.orange)
                }
                ForEach(Array(sessao.motor.trilha.suffix(9).enumerated()), id: \.offset) { _, linha in
                    Text(linha).font(.system(size: 9)).foregroundColor(.white.opacity(0.45))
                }
            }
            .padding(18)
            .background(.black.opacity(0.35))
            .cornerRadius(10)
            .padding(24)

            VStack {
                Spacer()
                HStack {
                    Button("voltar") { sessao.motor.fechar("voltar"); sessao.atual = nil }
                        .buttonStyle(.bordered)
                        .zIndex(10)
                    Spacer()
                }.padding(24)
            }
        }
    }
}

/// AVPlayerLayer em SwiftUI, sem os controles padrao.
struct VideoSuperficie: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> Superficie { let v = Superficie(); v.camada.player = player; return v }
    func updateUIView(_ ui: Superficie, context: Context) { ui.camada.player = player }

    final class Superficie: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var camada: AVPlayerLayer { layer as! AVPlayerLayer }
        override init(frame: CGRect) {
            super.init(frame: frame)
            camada.videoGravity = .resizeAspect
            backgroundColor = .black
        }
        required init?(coder: NSCoder) { fatalError() }
    }
}
