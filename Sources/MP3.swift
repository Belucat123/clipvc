import CLame
import Foundation

func encodeMP3(left: [Float], right: [Float], rate: Double = kRate) throws -> Data {
    guard let g = lame_init() else { throw AudioError("Starting the MP3 encoder", -1) }
    defer { lame_close(g) }
    lame_set_in_samplerate(g, Int32(rate))
    lame_set_num_channels(g, 2)
    lame_set_brate(g, 256)
    lame_set_quality(g, 2)
    try check(lame_init_params(g), "Configuring the MP3 encoder")
    var out = [UInt8](repeating: 0, count: left.count * 5 / 4 + 7200)
    let n = lame_encode_buffer_ieee_float(g, left, right, Int32(left.count), &out, Int32(out.count))
    guard n >= 0 else { throw AudioError("Encoding the MP3", n) }
    var data = Data(out[0..<Int(n)])
    let f = lame_encode_flush(g, &out, Int32(out.count))
    guard f >= 0 else { throw AudioError("Finishing the MP3", f) }
    data.append(contentsOf: out[0..<Int(f)])
    // The LAME tag tells players how much encoder padding to skip, so
    // clips keep their exact length however often they are cropped.
    let t = lame_get_lametag_frame(g, &out, out.count)
    if t > 0, t <= data.count { data.replaceSubrange(0..<t, with: out[0..<t]) }
    return data
}
