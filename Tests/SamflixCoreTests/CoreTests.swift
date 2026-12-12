import XCTest
@testable import SamflixCore

final class MPDTests: XCTestCase {

    func testDuracaoIso() {
        XCTAssertEqual(MPD.duracaoIso("PT2M0.120S")!, 120.12, accuracy: 0.001)
        XCTAssertEqual(MPD.duracaoIso("PT1H3M")!, 3780, accuracy: 0.001)
        XCTAssertEqual(MPD.duracaoIso("PT8S")!, 8, accuracy: 0.001)
        XCTAssertNil(MPD.duracaoIso("P1D"))
    }

    func testParseManifestoReal() throws {
        // recorte do manifesto que o CDN da operadora devolve
        let xml = """
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="dynamic" \
        timeShiftBufferDepth="PT2M0.120S" minimumUpdatePeriod="PT3S">
          <BaseURL>http://b45025.6.cdn.telefonica.com/45025/_-_tok_-_/index.mpd/</BaseURL>
          <Period id="1" start="PT0S">
            <AdaptationSet id="1" contentType="video" mimeType="video/mp4">
              <SegmentTemplate timescale="10000000" media="QualityLevels($Bandwidth$)/Fragments(video=$Time$)">
                <SegmentTimeline>
                  <S t="17970778540762140" d="60016000"/>
                  <S t="17970778600778140" d="60016000"/>
                </SegmentTimeline>
              </SegmentTemplate>
              <Representation id="video=4194304" bandwidth="4194304" width="1920" height="1080"/>
              <Representation id="video=96000" bandwidth="96000" width="426" height="240"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """.data(using: .utf8)!

        let m = try MPD.parse(xml)
        print("DIAG tipo=\(m.tipo) tsbd=\(String(describing: m.janelaAtras)) segs=\(m.segmentos.count) reps=\(m.representacoes.count) base=\(String(describing: m.baseURL?.absoluteString))")
        XCTAssertEqual(m.tipo, "dynamic")
        if let t = m.janelaAtras { XCTAssertEqual(t, 120.12, accuracy: 0.01) }
        else { XCTFail("sem timeShiftBufferDepth; xml tem \(xml.count) bytes") }
        XCTAssertEqual(m.segmentos.count, 2)
        if let primeiro = m.segmentos.first { XCTAssertEqual(primeiro.d, 6.0016, accuracy: 0.0001) }
        XCTAssertEqual(m.videos.count, 2)
        XCTAssertEqual(m.melhorVideo?.altura, 1080)

        if let melhor = m.melhorVideo, let u = m.urlFragmento(melhor, t: 17970778540762140) {
            print("DIAG url=\(u.absoluteString)")
            XCTAssertEqual(u.absoluteString,
                           "http://b45025.6.cdn.telefonica.com/45025/_-_tok_-_/index.mpd/QualityLevels(4194304)/Fragments(video=17970778540762140)")
        } else {
            XCTFail("nao montou a url do fragmento")
        }
    }
}

final class CENCTests: XCTestCase {

    /// Monta um par init/segmento CENC minimo e prova que a decifra devolve
    /// exatamente o claro original (AES-128-CTR, IV de 8 bytes, subamostras).
    func testIdaEVoltaComSubamostras() throws {
        let chave = Data((0..<16).map { UInt8($0) })
        let iv: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let claro = Data((0..<300).map { UInt8($0 % 251) })

        // subamostras: 100 bytes claros + 100 protegidos + 100 claros
        let subs: [(Int, Int)] = [(100, 100), (100, 0)]
        let cifrado = try cifraCTR(claro: claro, chave: chave, iv: iv, subs: subs)

        let initSeg = initFalso(kid: chave, ivSize: UInt8(iv.count), subs: true)
        let seg = segmentoFalso(payload: cifrado, iv: iv, subs: subs, tamanho: claro.count)

        let saida = try CENC.decifra(initSegment: initSeg, segmento: seg, chave: chave)
        let recorte = Data(saida[(saida.count - claro.count)...])
        if recorte != claro {
            let a = [UInt8](claro), b = [UInt8](recorte)
            var primeiro = -1
            for i in 0..<min(a.count, b.count) where a[i] != b[i] { primeiro = i; break }
            print("DIAG iguais=\(a.count) recorte=\(b.count) primeiro_diferente=\(primeiro)")
            if primeiro >= 0 {
                print("DIAG claro[\(primeiro)]=\(a[primeiro]) decifrado=\(b[primeiro])")
            }
        }
        XCTAssertEqual(recorte, claro, "a decifra tem que devolver o claro byte a byte")
    }

    // MARK: - fabricas de teste

    private func cifraCTR(claro: Data, chave: Data, iv: [UInt8], subs: [(Int, Int)]) throws -> Data {
        let bytes = [UInt8](claro)
        let ks = AES128.ctr([UInt8](chave), iv: iv, dados: [UInt8](repeating: 0, count: bytes.count))
        var out = bytes
        var p = 0
        for (c, prot) in subs {
            p += c
            if prot > 0 {
                for i in 0..<prot { out[p + i] ^= ks[p + i] }
                p += prot
            }
        }
        if p < bytes.count { for i in p..<bytes.count { out[i] ^= ks[i] } }
        return Data(out)
    }

    /// Vetor oficial (NIST SP 800-38A, AES-128-CTR, bloco 1).
    func testAesCtrNist() {
        let chave = Data([0x2b,0x7e,0x15,0x16,0x28,0xae,0xd2,0xa6,
                          0xab,0xf7,0x15,0x88,0x09,0xcf,0x4f,0x3c])
        let iv: [UInt8] = [0xf0,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,
                           0xf8,0xf9,0xfa,0xfb,0xfc,0xfd,0xfe,0xff]
        let claro = Data([0x6b,0xc1,0xbe,0xe2,0x2e,0x40,0x9f,0x96,
                          0xe9,0x3d,0x7e,0x11,0x73,0x93,0x17,0x2a])
        let ks = AES128.ctr([UInt8](chave), iv: iv, dados: [UInt8](claro))
        let esperado: [UInt8] = [0x87,0x4d,0x61,0x91,0xb6,0x20,0xe3,0x26,
                                 0x1b,0xef,0x68,0x64,0x99,0x0d,0xb6,0xce]
        XCTAssertEqual(ks, esperado, "AES-128-CTR fora do padrao NIST")
    }

    private func caixa(_ tipo: String, _ payload: Data) -> Data {
        var d = Data()
        var tam = UInt32(payload.count + 8).bigEndian
        d.append(Data(bytes: &tam, count: 4))
        d.append(Data(tipo.utf8))
        d.append(payload)
        return d
    }

    private func initFalso(kid: Data, ivSize: UInt8, subs: Bool) -> Data {
        var tenc = Data([0, 0, 0, 0])          // version 0 + flags
        tenc.append(0)                          // reserved
        tenc.append(0)                          // pattern (crypt/skip blocks)
        tenc.append(subs ? 1 : 0)               // default_isProtected
        tenc.append(ivSize)                     // default_Per_Sample_IV_Size
        tenc.append(kid)                        // default_KID (16)
        let schi = caixa("schi", caixa("tenc", tenc))
        let sinf = caixa("sinf", schi)
        var entry = Data(repeating: 0, count: 78)   // VisualSampleEntry
        entry.append(sinf)
        let stsd = caixa("stsd", Data([0, 0, 0, 0, 0, 0, 0, 1]) + caixa("encv", entry))
        let stbl = caixa("stbl", stsd)
        let minf = caixa("minf", stbl)
        let mdia = caixa("mdia", minf)
        let trak = caixa("trak", mdia)
        let moov = caixa("moov", trak)
        return caixa("ftyp", Data("isom".utf8)) + moov
    }

    private func segmentoFalso(payload: Data, iv: [UInt8], subs: [(Int, Int)], tamanho: Int) -> Data {
        // tamanhos sao conhecidos antes de escrever, entao o data-offset do trun
        // ja sai certo (relativo ao inicio do moof, com default-base-is-moof)
        var tfhd = Data([0, 0x02, 0x00, 0x00])          // flags: default-base-is-moof
        tfhd.append(contentsOf: [0, 0, 0, 1])           // track_ID
        let trafTfhd = caixa("tfhd", tfhd)

        var senc = Data([0, 0, 0, 0x02])                // flags: subsample encryption
        senc.append(contentsOf: [0, 0, 0, 1])           // sample_count
        senc.append(contentsOf: iv)
        var q: UInt16 = UInt16(subs.count).bigEndian
        senc.append(Data(bytes: &q, count: 2))
        for (c, prot) in subs {
            var cc: UInt16 = UInt16(c).bigEndian
            var pp: UInt32 = UInt32(prot).bigEndian
            senc.append(Data(bytes: &cc, count: 2))
            senc.append(Data(bytes: &pp, count: 4))
        }
        let trafSenc = caixa("senc", senc)

        var trun = Data([0, 0x00, 0x02, 0x01])          // data-offset + sample-size
        trun.append(contentsOf: [0, 0, 0, 1])           // sample_count
        trun.append(contentsOf: [0, 0, 0, 0])           // data_offset (preenchido abaixo)
        var tam: UInt32 = UInt32(tamanho).bigEndian
        trun.append(Data(bytes: &tam, count: 4))

        let tamanhoTraf = 8 + trafTfhd.count + (8 + trun.count) + trafSenc.count
        let tamanhoMoof = 8 + tamanhoTraf
        let delta = Int32(tamanhoMoof + 8)              // + cabecalho do mdat
        trun.replaceSubrange(8..<12, with: withUnsafeBytes(of: delta.bigEndian) { Data($0) })

        let traf = caixa("traf", trafTfhd + caixa("trun", trun) + trafSenc)
        let moof = caixa("moof", traf)
        return moof + caixa("mdat", payload)
    }
}
