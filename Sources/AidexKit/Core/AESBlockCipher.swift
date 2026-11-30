import CommonCrypto
import Foundation

/// Shared CCCrypt(AES) wrapper. Key derivation, mode, and padding choice stay
/// driver-specific (Ottai/iCan/AiDex differ there) — this only removes the
/// duplicated unsafe-pointer CCCrypt call each driver was hand-rolling.
enum AESBlockCipher {
    static func run(
        _ operation: CCOperation,
        options: CCOptions,
        key: Data,
        keyLength: Int? = nil,
        iv: Data? = nil,
        data: Data
    ) -> Data? {
        let capacity = data.count + kCCBlockSizeAES128
        var outBytes = [UInt8](repeating: 0, count: capacity)
        var outLength = capacity
        let kLen = keyLength ?? key.count

        let status = key.withUnsafeBytes { keyPtr -> CCCryptorStatus in
            data.withUnsafeBytes { dataPtr -> CCCryptorStatus in
                if let iv {
                    return iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            options,
                            keyPtr.baseAddress,
                            kLen,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress,
                            data.count,
                            &outBytes,
                            capacity,
                            &outLength
                        )
                    }
                } else {
                    return CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyPtr.baseAddress,
                        kLen,
                        nil,
                        dataPtr.baseAddress,
                        data.count,
                        &outBytes,
                        capacity,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(outBytes.prefix(outLength))
    }
}
