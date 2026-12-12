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
        XCTAssertEqual(m.tipo, "dynamic")
        XCTAssertEqual(m.janelaAtras!, 120.12, accuracy: 0.01)
        XCTAssertEqual(m.segmentos.count, 2)
        XCTAssertEqual(m.segmentos[0].d, 6.0016, accuracy: 0.0001)
        XCTAssertEqual(m.videos.count, 2)
        XCTAssertEqual(m.melhorVideo?.altura, 1080)

        let u = m.urlFragmento(m.melhorVideo!, t: 17970778540762140)
        XCTAssertEqual(u?.absoluteString,
                       "http://b45025.6.cdn.telefonica.com/45025/_-_tok_-_/index.mpd/QualityLevels(4194304)/Fragments(video=17970778540762140)")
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

        let initSeg = initFalso(kid: chave, ivSize: 8, subs: true)
        let seg = segmentoFalso(payload: cifrado, iv: iv, subs: subs, tamanho: claro.count)

        let saida = try CENC.decifra(initSegment: initSeg, segmento: seg, chave: chave)
        let recorte = saida[(saida.count - claro.count)...]
        XCTAssertEqual(Data(recorte), claro, "a decifra tem que devolver o claro byte a byte")
    }

    // MARK: - fabricas de teste

    private func cifraCTR(claro: Data, chave: Data, iv: [UInt8], subs: [(Int, Int)]) throws -> Data {
        let ref = try CENC.ctr([UInt8](chave), iv)
        defer { CCCryptorRelease(ref) }
        var out = Data()
        var p = 0
        let bytes = [UInt8](claro)
        for (c, prot) in subs {
            if c > 0 { out.append(contentsOf: bytes[p..<(p + c)]) }
            p += c
            if prot > 0 {
                out.append(contentsOf: CENC.aplicar(ref, bytes[p..<(p + prot)]))
                p += prot
            }
        }
        if p < bytes.count { out.append(contentsOf: bytes[p...]) }
        return out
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
        tenc.append(subs ? 1 : 0)               // default_isProtected
        tenc.append(ivSize)                     // default_Per_Sample_IV_Size
        tenc.append(kid)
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
