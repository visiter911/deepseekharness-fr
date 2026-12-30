// SPDX-License-Identifier: Apache-2.0
#include "dsh/core/status.h"

namespace dsh {

const char* ErrorCodeName(ErrorCode code) {
  switch (code) {
    case ErrorCode::kOk: return "ok";
    case ErrorCode::kArgumentsInvalid: return "gateway/arguments-invalid";
    case ErrorCode::kGatewayInternal: return "gateway/internal";
    case ErrorCode::kNotFound: return "gateway/not-found";
    case ErrorCode::kUnsupported: return "gateway/unsupported";
    case ErrorCode::kUnauthenticated: return "gateway/unauthenticated";
    case ErrorCode::kForbidden: return "gateway/forbidden";
    case ErrorCode::kWorkspaceInvalidPath: return "workspace/invalid-path";
    case ErrorCode::kWorkspaceNameConflict: return "workspace/name-conflict";
    case ErrorCode::kWorkspaceNotFound: return "workspace/not-found";
    case ErrorCode::kWorkspaceSessionOwned: return "workspace/session-owned";
    // 原版 workspace-controller/src/commands.ts:287-289：pin 已归档会话时把
    // WorkspaceArchivedSessionPinError 映射成 RemoteError('gateway/bad-request')。
    case ErrorCode::kWorkspaceArchivedSessionPin: return "gateway/bad-request";
    case ErrorCode::kSessionNotFound: return "session/not-found";
    case ErrorCode::kDirectoryPickerUnavailable: return "directory-picker/unavailable";
    case ErrorCode::kTransport: return "transport/error";
    case ErrorCode::kIo: return "io/error";
    case ErrorCode::kParse: return "parse/error";
    case ErrorCode::kDisconnected: return "transport/disconnected";
    // ---- LLM 失败码：wire 字符串逐字等于原版 LLM_FAILURE_CODES 的键名
    //      （@deepseek-ai/dsh-llm/src/error.ts:17-71），客户端按同一份词表读。
    case ErrorCode::kLlmAborted: return "ABORTED";
    case ErrorCode::kLlmAccountQuota: return "ACCOUNT_QUOTA";
    case ErrorCode::kLlmAccountSignInRequired: return "ACCOUNT_SIGN_IN_REQUIRED";
    case ErrorCode::kLlmAccountTokenInvalid: return "ACCOUNT_TOKEN_INVALID";
    case ErrorCode::kLlmAuth: return "AUTH";
    case ErrorCode::kLlmClientUpgradeRequired: return "CLIENT_UPGRADE_REQUIRED";
    case ErrorCode::kLlmContentRefused: return "CONTENT_REFUSED";
    case ErrorCode::kLlmContextWindowExceeded: return "CONTEXT_WINDOW_EXCEEDED";
    case ErrorCode::kLlmDiscoveryFailed: return "DISCOVERY_FAILED";
    case ErrorCode::kLlmDiscoveryUnsupported: return "DISCOVERY_UNSUPPORTED";
    case ErrorCode::kLlmDuplicateAdapter: return "DUPLICATE_ADAPTER";
    case ErrorCode::kLlmDuplicateDirectory: return "DUPLICATE_DIRECTORY";
    case ErrorCode::kLlmDuplicateDiscovery: return "DUPLICATE_DISCOVERY";
    case ErrorCode::kLlmEmptyResponse: return "EMPTY_RESPONSE";
    case ErrorCode::kLlmFilesApi: return "FILES_API";
    case ErrorCode::kLlmImageOffloadRequired: return "IMAGE_OFFLOAD_REQUIRED";
    case ErrorCode::kLlmInvalidAdapter: return "INVALID_ADAPTER";
    case ErrorCode::kLlmInvalidCatalog: return "INVALID_CATALOG";
    case ErrorCode::kLlmInvalidConfig: return "INVALID_CONFIG";
    case ErrorCode::kLlmInvalidCredential: return "INVALID_CREDENTIAL";
    case ErrorCode::kLlmInvalidDirectory: return "INVALID_DIRECTORY";
    case ErrorCode::kLlmInvalidDiscovery: return "INVALID_DISCOVERY";
    case ErrorCode::kLlmInvalidModelContext: return "INVALID_MODEL_CONTEXT";
    case ErrorCode::kLlmInvalidModelInfo: return "INVALID_MODEL_INFO";
    case ErrorCode::kLlmInvalidModelMaxTokens: return "INVALID_MODEL_MAX_TOKENS";
    case ErrorCode::kLlmInvalidModelReasoning: return "INVALID_MODEL_REASONING";
    case ErrorCode::kLlmInvalidPreparedCall: return "INVALID_PREPARED_CALL";
    case ErrorCode::kLlmInvalidReplayState: return "INVALID_REPLAY_STATE";
    case ErrorCode::kLlmInvalidRequest: return "INVALID_REQUEST";
    case ErrorCode::kLlmInvalidResponse: return "INVALID_RESPONSE";
    case ErrorCode::kLlmInvalidToolArguments: return "INVALID_TOOL_ARGUMENTS";
    case ErrorCode::kLlmMalformedResponse: return "MALFORMED_RESPONSE";
    case ErrorCode::kLlmMissingCredential: return "MISSING_CREDENTIAL";
    case ErrorCode::kLlmModelSwitchCompactionFailed: return "MODEL_SWITCH_COMPACTION_FAILED";
    case ErrorCode::kLlmModelUnsupported: return "MODEL_UNSUPPORTED";
    case ErrorCode::kLlmNoAdapter: return "NO_ADAPTER";
    case ErrorCode::kLlmNoCredentialStore: return "NO_CREDENTIAL_STORE";
    case ErrorCode::kLlmNoDiscovery: return "NO_DISCOVERY";
    case ErrorCode::kLlmPiAiError: return "PI_AI_ERROR";
    case ErrorCode::kLlmQuota: return "QUOTA";
    case ErrorCode::kLlmRateLimit: return "RATE_LIMIT";
    case ErrorCode::kLlmRegistrationDisposed: return "REGISTRATION_DISPOSED";
    case ErrorCode::kLlmRequestExtension: return "REQUEST_EXTENSION";
    case ErrorCode::kLlmRequestHeaders: return "REQUEST_HEADERS";
    case ErrorCode::kLlmServer: return "SERVER";
    case ErrorCode::kLlmStreamClosed: return "STREAM_CLOSED";
    case ErrorCode::kLlmTimeout: return "TIMEOUT";
    case ErrorCode::kLlmTransport: return "TRANSPORT";
    case ErrorCode::kLlmUnknown: return "UNKNOWN";
    case ErrorCode::kLlmUnknownModel: return "UNKNOWN_MODEL";
    case ErrorCode::kLlmUnstorableProviderId: return "UNSTORABLE_PROVIDER_ID";
    case ErrorCode::kLlmUnsupportedContent: return "UNSUPPORTED_CONTENT";
    case ErrorCode::kLlmUnsupportedOption: return "UNSUPPORTED_OPTION";
    case ErrorCode::kLlmUnsupportedReasoningEffort: return "UNSUPPORTED_REASONING_EFFORT";
  }
  return "gateway/internal";
}

bool IsLlmFailureCode(ErrorCode code) {
  switch (code) {
    case ErrorCode::kLlmAborted:
    case ErrorCode::kLlmAccountQuota:
    case ErrorCode::kLlmAccountSignInRequired:
    case ErrorCode::kLlmAccountTokenInvalid:
    case ErrorCode::kLlmAuth:
    case ErrorCode::kLlmClientUpgradeRequired:
    case ErrorCode::kLlmContentRefused:
    case ErrorCode::kLlmContextWindowExceeded:
    case ErrorCode::kLlmDiscoveryFailed:
    case ErrorCode::kLlmDiscoveryUnsupported:
    case ErrorCode::kLlmDuplicateAdapter:
    case ErrorCode::kLlmDuplicateDirectory:
    case ErrorCode::kLlmDuplicateDiscovery:
    case ErrorCode::kLlmEmptyResponse:
    case ErrorCode::kLlmFilesApi:
    case ErrorCode::kLlmImageOffloadRequired:
    case ErrorCode::kLlmInvalidAdapter:
    case ErrorCode::kLlmInvalidCatalog:
    case ErrorCode::kLlmInvalidConfig:
    case ErrorCode::kLlmInvalidCredential:
    case ErrorCode::kLlmInvalidDirectory:
    case ErrorCode::kLlmInvalidDiscovery:
    case ErrorCode::kLlmInvalidModelContext:
    case ErrorCode::kLlmInvalidModelInfo:
    case ErrorCode::kLlmInvalidModelMaxTokens:
    case ErrorCode::kLlmInvalidModelReasoning:
    case ErrorCode::kLlmInvalidPreparedCall:
    case ErrorCode::kLlmInvalidReplayState:
    case ErrorCode::kLlmInvalidRequest:
    case ErrorCode::kLlmInvalidResponse:
    case ErrorCode::kLlmInvalidToolArguments:
    case ErrorCode::kLlmMalformedResponse:
    case ErrorCode::kLlmMissingCredential:
    case ErrorCode::kLlmModelSwitchCompactionFailed:
    case ErrorCode::kLlmModelUnsupported:
    case ErrorCode::kLlmNoAdapter:
    case ErrorCode::kLlmNoCredentialStore:
    case ErrorCode::kLlmNoDiscovery:
    case ErrorCode::kLlmPiAiError:
    case ErrorCode::kLlmQuota:
    case ErrorCode::kLlmRateLimit:
    case ErrorCode::kLlmRegistrationDisposed:
    case ErrorCode::kLlmRequestExtension:
    case ErrorCode::kLlmRequestHeaders:
    case ErrorCode::kLlmServer:
    case ErrorCode::kLlmStreamClosed:
    case ErrorCode::kLlmTimeout:
    case ErrorCode::kLlmTransport:
    case ErrorCode::kLlmUnknown:
    case ErrorCode::kLlmUnknownModel:
    case ErrorCode::kLlmUnstorableProviderId:
    case ErrorCode::kLlmUnsupportedContent:
    case ErrorCode::kLlmUnsupportedOption:
    case ErrorCode::kLlmUnsupportedReasoningEffort:
      return true;
    default:
      return false;
  }
}

bool IsLlmRetryChoiceCode(ErrorCode code) {
  switch (code) {
    // 0.2.2：error.ts:31 EMPTY_RESPONSE、:48 MALFORMED_RESPONSE、:56 QUOTA、
    // :57 RATE_LIMIT、:61 SERVER、:62 STREAM_CLOSED、:63 TIMEOUT、:64 TRANSPORT；
    // rc2 新增 :50 INVALID_TOOL_ARGUMENTS（同样标 retryChoice）。
    case ErrorCode::kLlmEmptyResponse:
    case ErrorCode::kLlmInvalidToolArguments:
    case ErrorCode::kLlmMalformedResponse:
    case ErrorCode::kLlmQuota:
    case ErrorCode::kLlmRateLimit:
    case ErrorCode::kLlmServer:
    case ErrorCode::kLlmStreamClosed:
    case ErrorCode::kLlmTimeout:
    case ErrorCode::kLlmTransport:
      return true;
    default:
      return false;
  }
}

bool IsLlmDefaultRetryableCode(ErrorCode code) {
  switch (code) {
    // rc2 retry-policy.ts:19-26 DEFAULT_RETRYABLE_CODES（0.2.2 是 :19-25，多一个
    // INVALID_TOOL_ARGUMENTS）。顺序照原版字面量：EMPTY_RESPONSE,
    // INVALID_TOOL_ARGUMENTS, RATE_LIMIT, SERVER, TIMEOUT, TRANSPORT。
    case ErrorCode::kLlmEmptyResponse:
    case ErrorCode::kLlmInvalidToolArguments:
    case ErrorCode::kLlmRateLimit:
    case ErrorCode::kLlmServer:
    case ErrorCode::kLlmTimeout:
    case ErrorCode::kLlmTransport:
      return true;
    default:
      return false;
  }
}

}  // namespace dsh
