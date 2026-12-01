import CredentialProvider from '@deepseek-ai/dsh-credentials'
import { iosHost } from './index.mjs'

const ephemeralRecords = new Map()

const OFFICIAL_DEEPSEEK_BASE_URL = 'https://api.deepseek.com'

export const IMAGEGEN_CREDENTIAL_REFS = new Set([
  'GEMINI_API_KEY',
  'OPENAI_API_KEY',
  'OPENAI_COMPAT_API_KEY',
  'ARK_API_KEY',
  'DASHSCOPE_API_KEY',
  'XAI_API_KEY',
  'ZHIPUAI_API_KEY',
])

const KEYCHAIN_MANAGED_REFS = new Set([
  'DEEPSEEK_API_KEY',
  'DEEPSEEK_SEARCH_API_KEY',
  ...IMAGEGEN_CREDENTIAL_REFS,
])

export default class IosKeychainCredentials extends CredentialProvider {
  async resolve(ref) {
    if (!KEYCHAIN_MANAGED_REFS.has(ref)) return undefined
    const { rpc, runtime } = iosHost()
    if (IMAGEGEN_CREDENTIAL_REFS.has(ref)) {
      if (runtime?.readySent === false) return undefined
      const result = await rpc.request('credential.resolve', { ref, scope: 'imagegen' })
      return typeof result?.value === 'string' && result.value.length
        ? { value: result.value, source: 'ios-keychain' } : undefined
    }
    const apiBaseURL = ref === 'DEEPSEEK_SEARCH_API_KEY' ? OFFICIAL_DEEPSEEK_BASE_URL : runtime.apiBaseURL
    const result = await rpc.request('credential.resolve', { ref, apiBaseURL })
    return typeof result?.value === 'string' && result.value.length
      ? { value: result.value, source: 'ios-keychain' } : undefined
  }
  async describe(ref) {
    if (!KEYCHAIN_MANAGED_REFS.has(ref)) return { configured: false, writable: false }
    const { rpc, runtime } = iosHost()
    if (IMAGEGEN_CREDENTIAL_REFS.has(ref)) {
      if (runtime?.readySent === false) return { configured: false, writable: false }
      const result = await rpc.request('credential.describe', { ref, scope: 'imagegen' })
      return { configured: result?.configured === true, source: result?.configured ? 'ios-keychain' : undefined, writable: false }
    }
    const apiBaseURL = ref === 'DEEPSEEK_SEARCH_API_KEY' ? OFFICIAL_DEEPSEEK_BASE_URL : runtime.apiBaseURL
    const result = await rpc.request('credential.describe', { ref, apiBaseURL })
    return { configured: result?.configured === true, source: result?.configured ? 'ios-keychain' : undefined, writable: false }
  }
  async set() { throw new Error('Credentials are managed by iOS Keychain settings') }
  async unset() { throw new Error('Credentials are managed by iOS Keychain settings') }
  async readRecord(ref) {
    if (KEYCHAIN_MANAGED_REFS.has(ref)) return undefined
    const value = ephemeralRecords.get(ref)
    return value === undefined ? undefined : { value, source: 'ios-ephemeral' }
  }
  async describeRecord(ref) {
    if (KEYCHAIN_MANAGED_REFS.has(ref)) return { configured: false, writable: false }
    const configured = ephemeralRecords.has(ref)
    return { configured, source: configured ? 'ios-ephemeral' : undefined, writable: true }
  }
  async listRecords() { return [...ephemeralRecords.keys()] }
  async modifyRecord(ref, updater) {
    if (KEYCHAIN_MANAGED_REFS.has(ref)) throw new Error('Credentials are managed by iOS Keychain settings')
    const current = ephemeralRecords.get(ref)
    const next = await updater(current)
    if (next === undefined) ephemeralRecords.delete(ref)
    else ephemeralRecords.set(ref, next)
    return next
  }
  async deleteRecord(ref) {
    if (KEYCHAIN_MANAGED_REFS.has(ref)) throw new Error('Credentials are managed by iOS Keychain settings')
    ephemeralRecords.delete(ref)
  }
}
