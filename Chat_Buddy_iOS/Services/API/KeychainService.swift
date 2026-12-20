import Foundation
import Security
import LocalAuthentication
import os

enum KeychainError: LocalizedError {
    case encodingFailed
    case accessControlCreationFailed
    case itemAddFailed(OSStatus)
    case itemUpdateFailed(OSStatus)
    case itemDeleteFailed(OSStatus)
    case unexpectedStatus(OSStatus)
    case itemNotFound
    case unexpectedData
    case biometricNotAvailable
    case biometricFailed
    case authenticationCanceled
    case authenticationFailed

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode data"
        case .accessControlCreationFailed:
            return "Failed to create access control"
        case .itemAddFailed(let status):
            return "Failed to add item to keychain: \(status)"
        case .itemUpdateFailed(let status):
            return "Failed to update item in keychain: \(status)"
        case .itemDeleteFailed(let status):
            return "Failed to delete item from keychain: \(status)"
        case .unexpectedStatus(let status):
            return "Unexpected keychain status: \(status)"
        case .itemNotFound:
            return "Item not found in keychain"
        case .unexpectedData:
            return "Unexpected data format"
        case .biometricNotAvailable:
            return "Biometric authentication not available"
        case .biometricFailed:
            return "Biometric authentication failed"
        case .authenticationCanceled:
            return "Authentication canceled"
        case .authenticationFailed:
            return "Authentication failed"
        }
    }
}

enum KeychainService {
    private static let service = "com.chatbuddy.ios"
    private static let logger = Logger.app(category: "KeychainService")

    static func set(_ key: String, value: String, requireBiometric: Bool = false, context: LAContext? = nil) throws {
        guard let data = value.data(using: .utf8) else {
            logger.error("Failed to encode value for key: \(key)")
            throw KeychainError.encodingFailed
        }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecAttrService: service
        ]

        let accessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var attributesToUpdate: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: accessible
        ]

        var addQuery = query
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = accessible

        var biometricAccessControl: SecAccessControl?
        var existingAccessControl: SecAccessControl?
        if requireBiometric {
            var error: Unmanaged<CFError>?
            guard let accessControl = SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                accessible,
                .biometryCurrentSet,
                &error
            ) else {
                logger.error("Failed to create access control for biometric protection")
                throw KeychainError.accessControlCreationFailed
            }

            biometricAccessControl = accessControl
            attributesToUpdate[kSecAttrAccessControl] = accessControl
            addQuery[kSecAttrAccessControl] = accessControl
        } else {
            attributesToUpdate[kSecAttrAccessControl] = kCFNull
        }

        if let authContext = context {
            addQuery[kSecUseAuthenticationContext] = authContext
        }

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            return

        case errSecItemNotFound:
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                logger.error("Failed to add item for key \(key): \(addStatus)")
                throw KeychainError.itemAddFailed(addStatus)
            }

        case errSecParam, errSecInvalidItemRef:
            // Access-control transitions (e.g., non-biometric <-> biometric) can reject
            // in-place SecItemUpdate; preserve existing data as rollback before replacing.
            let existingData = try? copyExistingData(for: key, context: context)
            existingAccessControl = copyExistingAccessControl(for: key, context: context)
            let deleteStatus = SecItemDelete(query as CFDictionary)
            guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
                logger.error("Failed to replace item during access-control update for key \(key): \(deleteStatus)")
                throw KeychainError.itemDeleteFailed(deleteStatus)
            }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                if let existingData {
                    var rollbackQuery = query
                    rollbackQuery[kSecValueData] = existingData
                    rollbackQuery[kSecAttrAccessible] = accessible
                    if let biometricAccessControl, requireBiometric {
                        rollbackQuery[kSecAttrAccessControl] = biometricAccessControl
                    } else if let existingAccessControl {
                        rollbackQuery[kSecAttrAccessControl] = existingAccessControl
                    }
                    if let authContext = context {
                        rollbackQuery[kSecUseAuthenticationContext] = authContext
                    }
                    let rollbackStatus = SecItemAdd(rollbackQuery as CFDictionary, nil)
                    if rollbackStatus != errSecSuccess && rollbackStatus != errSecDuplicateItem {
                        logger.error("Failed to rollback item for key \(key): \(rollbackStatus)")
                    }
                }
                logger.error("Failed to add updated item for key \(key): \(addStatus)")
                throw KeychainError.itemAddFailed(addStatus)
            }

        default:
            logger.error("Failed to update item for key \(key): \(updateStatus)")
            throw KeychainError.itemUpdateFailed(updateStatus)
        }
    }

    private static func copyExistingAccessControl(for key: String, context: LAContext? = nil) -> SecAccessControl? {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecAttrService: service,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        if let authContext = context {
            query[kSecUseAuthenticationContext] = authContext
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let attributes = result as? [CFString: Any] else {
            return nil
        }
        guard let rawAccessControl = attributes[kSecAttrAccessControl] else {
            return nil
        }
        let cfValue = rawAccessControl as CFTypeRef
        guard CFGetTypeID(cfValue) == SecAccessControlGetTypeID() else {
            return nil
        }
        return (cfValue as! SecAccessControl)
    }

    private static func copyExistingData(for key: String, context: LAContext? = nil) throws -> Data? {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecAttrService: service,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        if let authContext = context {
            query[kSecUseAuthenticationContext] = authContext
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        return result as? Data
    }

    static func get(_ key: String, context: LAContext? = nil) throws -> String? {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecAttrService: service,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        if let authContext = context {
            query[kSecUseAuthenticationContext] = authContext
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let string = String(data: data, encoding: .utf8) else {
                logger.error("Unexpected data format for key: \(key)")
                throw KeychainError.unexpectedData
            }
            return string

        case errSecItemNotFound:
            return nil

        case errSecUserCanceled:
            logger.notice("Authentication canceled for key: \(key)")
            throw KeychainError.authenticationCanceled

        case errSecAuthFailed:
            logger.warning("Authentication failed for key: \(key)")
            throw KeychainError.authenticationFailed

        case errSecInteractionNotAllowed:
            logger.warning("Keychain interaction is not available for key: \(key)")
            throw KeychainError.biometricNotAvailable

        default:
            logger.error("Keychain error for key \(key): \(status)")
            throw KeychainError.unexpectedStatus(status)
        }
    }

    static func delete(_ key: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecAttrService: service
        ]

        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            logger.error("Failed to delete key \(key): \(status)")
            throw KeychainError.itemDeleteFailed(status)
        }
    }

    static func exists(_ key: String) -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecAttrService: service,
            kSecReturnData: false
        ]

        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func isBiometricAvailable() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    static func clearAll() throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service
        ]

        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            logger.error("Failed to clear all items: \(status)")
            throw KeychainError.itemDeleteFailed(status)
        }
    }
}
