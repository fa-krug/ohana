import Foundation

nonisolated extension URLRequest {
    /// The body as a stub `URLProtocol` gets it: `URLSession` hands it over as a stream.
    var sentBody: Data {
        guard let stream = httpBodyStream else { return httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 {
            data.append(buffer, count: read)
        }
        return data
    }
}

nonisolated extension URLProtocol {
    /// Ends the stubbed request to `url` with `status` and `data`.
    func answer(_ url: URL, _ status: Int, _ data: Data) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
