// SPDX-License-Identifier: Apache-2.0
// include/dsh/core/status.h —— 全库唯一的错误表示。
//
// 设计约束：
//   * 不用异常跨模块边界（Android/FFI 上异常代价不可控）；
//   * 错误必须带可机器判别的 code 与可人读的 message；
//   * code 直接对齐原版 gateway 的错误码，便于客户端原样透传。
#pragma once

#include <string>
#include <utility>

namespace dsh {

/// 错误码。取值与原版 `packages/api/gateway` 的 TypertGatewayError 对齐。
enum class ErrorCode {
  kOk = 0,

  // ---- 协议层 ----
  kArgumentsInvalid,   ///< gateway/arguments-invalid
  kGatewayInternal,    ///< gateway/internal
  kNotFound,           ///< 端点不存在
  kUnsupported,        ///< 端点在原版存在但本实现未实现

  // ---- 凭据 ----
  kUnauthenticated,    ///< 401
  kForbidden,          ///< 403

  // ---- 领域 ----
  kWorkspaceInvalidPath,
  kWorkspaceNameConflict,
  kWorkspaceNotFound,
  /// 0.4：会话已被**另一个**工作区记账（原版 WorkspaceSessionOwnedError）。
  kWorkspaceSessionOwned,
  /// 0.4 rc.1：置顶一个已归档会话（原版 WorkspaceArchivedSessionPinError）。
  /// 置顶与归档互斥；workspace-controller/src/commands.ts:287-289 把它映射成
  /// gateway/bad-request（details 为空对象），所以这里的码名直接就是该 wire 码。
  kWorkspaceArchivedSessionPin,
  kSessionNotFound,
  kDirectoryPickerUnavailable,

  // ---- 基础设施 ----
  kTransport,
  kIo,
  kParse,
  kDisconnected,

  // ---- LLM 失败码（逐字照原版 @deepseek-ai/dsh-llm/src/error.ts:17-71
  //      LLM_FAILURE_CODES，行号见每行注释）----
  //
  // 命名口径：C++ 标识符按本文件既有风格（k + UpperCamel），**wire 字符串
  // 逐字等于原版的键名**（SCREAMING_SNAKE），见 status.cc 的 ErrorCodeName。
  // 加 kLlm 前缀的唯一原因是本枚举已有同名语义的码（kTransport 的 wire 是
  // "transport/error"，与原版 LLM 码 "TRANSPORT" 不是同一个东西，不能合并）。
  //
  // 原版把其中 8 个标成 retryChoice（error.ts:31/48/56/57/61/62/63/64），
  // 表示「可选进 provider 重试策略的 retryableCodes」，不等于默认重试；
  // 默认集合见 dsh-llm/src/retry-policy.ts:19-25（EMPTY_RESPONSE / RATE_LIMIT /
  // SERVER / TIMEOUT / TRANSPORT）。IsLlmRetryChoiceCode() 给出这 8 个。
  //
  // 原版类型还允许未分类的 `HTTP_<number>`（error.ts:74 BuiltinLlmFailureCode
  // 的模板字面量分支）；那是动态字符串，不是枚举值，故不在此表内。
  kLlmAborted,                     ///< ABORTED（error.ts:18）
  kLlmAccountQuota,                ///< ACCOUNT_QUOTA（:19）
  kLlmAccountSignInRequired,       ///< ACCOUNT_SIGN_IN_REQUIRED（:20）
  kLlmAccountTokenInvalid,         ///< ACCOUNT_TOKEN_INVALID（:21）
  kLlmAuth,                        ///< AUTH（:22）
  kLlmClientUpgradeRequired,       ///< CLIENT_UPGRADE_REQUIRED（:23）
  kLlmContentRefused,              ///< CONTENT_REFUSED（:24）
  kLlmContextWindowExceeded,       ///< CONTEXT_WINDOW_EXCEEDED（:25）
  kLlmDiscoveryFailed,             ///< DISCOVERY_FAILED（:26）
  kLlmDiscoveryUnsupported,        ///< DISCOVERY_UNSUPPORTED（:27）
  kLlmDuplicateAdapter,            ///< DUPLICATE_ADAPTER（:28）
  kLlmDuplicateDirectory,          ///< DUPLICATE_DIRECTORY（:29）
  kLlmDuplicateDiscovery,          ///< DUPLICATE_DISCOVERY（:30）
  kLlmEmptyResponse,               ///< EMPTY_RESPONSE（:31，retryChoice）
  kLlmFilesApi,                    ///< FILES_API（:32）
  kLlmImageOffloadRequired,        ///< IMAGE_OFFLOAD_REQUIRED（:33）
  kLlmInvalidAdapter,              ///< INVALID_ADAPTER（:34）
  kLlmInvalidCatalog,              ///< INVALID_CATALOG（:35）
  kLlmInvalidConfig,               ///< INVALID_CONFIG（:36）
  kLlmInvalidCredential,           ///< INVALID_CREDENTIAL（:37）
  kLlmInvalidDirectory,            ///< INVALID_DIRECTORY（:38）
  kLlmInvalidDiscovery,            ///< INVALID_DISCOVERY（:39）
  kLlmInvalidModelContext,         ///< INVALID_MODEL_CONTEXT（:40）
  kLlmInvalidModelInfo,            ///< INVALID_MODEL_INFO（:41）
  kLlmInvalidModelMaxTokens,       ///< INVALID_MODEL_MAX_TOKENS（:42）
  kLlmInvalidModelReasoning,       ///< INVALID_MODEL_REASONING（:43）
  kLlmInvalidPreparedCall,         ///< INVALID_PREPARED_CALL（:44）
  kLlmInvalidReplayState,          ///< INVALID_REPLAY_STATE（:45）
  kLlmInvalidRequest,              ///< INVALID_REQUEST（:46）
  kLlmInvalidResponse,             ///< INVALID_RESPONSE（:47）
  // rc2 新增码：原版 0.3.0-rc.2 的 dsh-llm/src/error.ts:50 把
  // INVALID_TOOL_ARGUMENTS 插在 INVALID_RESPONSE 与 MALFORMED_RESPONSE 之间，
  // 标 retryChoice（:50），并纳入默认重试集合（retry-policy.ts:19-26）。
  // 语义：模型给出的工具参数**不是单个 JSON 对象**时，在任何工具执行之前失败
  // （llm-deepseek/src/translate.ts:91-104 的 checkToolArguments）。
  // 这是适配器级失败（不是协议违规 MALFORMED_RESPONSE），所以本轮以它收尾。
  kLlmInvalidToolArguments,        ///< INVALID_TOOL_ARGUMENTS（:50，retryChoice）
  kLlmMalformedResponse,           ///< MALFORMED_RESPONSE（:48，retryChoice）
  kLlmMissingCredential,           ///< MISSING_CREDENTIAL（:49）
  kLlmModelSwitchCompactionFailed, ///< MODEL_SWITCH_COMPACTION_FAILED（:50）
  kLlmModelUnsupported,            ///< MODEL_UNSUPPORTED（:51）
  kLlmNoAdapter,                   ///< NO_ADAPTER（:52）
  kLlmNoCredentialStore,           ///< NO_CREDENTIAL_STORE（:53）
  kLlmNoDiscovery,                 ///< NO_DISCOVERY（:54）
  kLlmPiAiError,                   ///< PI_AI_ERROR（:55）
  kLlmQuota,                       ///< QUOTA（:56，retryChoice）
  kLlmRateLimit,                   ///< RATE_LIMIT（:57，retryChoice）
  kLlmRegistrationDisposed,        ///< REGISTRATION_DISPOSED（:58）
  kLlmRequestExtension,            ///< REQUEST_EXTENSION（:59）
  kLlmRequestHeaders,              ///< REQUEST_HEADERS（:60）
  kLlmServer,                      ///< SERVER（:61，retryChoice）
  kLlmStreamClosed,                ///< STREAM_CLOSED（:62，retryChoice）
  kLlmTimeout,                     ///< TIMEOUT（:63，retryChoice）
  kLlmTransport,                   ///< TRANSPORT（:64，retryChoice）
  kLlmUnknown,                     ///< UNKNOWN（:65）
  kLlmUnknownModel,                ///< UNKNOWN_MODEL（:66）
  kLlmUnstorableProviderId,        ///< UNSTORABLE_PROVIDER_ID（:67）
  kLlmUnsupportedContent,          ///< UNSUPPORTED_CONTENT（:68）
  kLlmUnsupportedOption,           ///< UNSUPPORTED_OPTION（:69）
  kLlmUnsupportedReasoningEffort,  ///< UNSUPPORTED_REASONING_EFFORT（:70）
};

/// @returns 错误码的 wire 字符串（客户端原样透传）。
const char* ErrorCodeName(ErrorCode code);

/// 该码是否属于原版 LLM 失败码表（@deepseek-ai/dsh-llm/src/error.ts:17-71）。
bool IsLlmFailureCode(ErrorCode code);

/// 该码是否是原版标了 `retryChoice` 的 8 个之一。
///
/// 依据 error.ts:77-80 `RETRY_CODE_CHOICES`：只挑 `'retryChoice' in code` 的项，
/// 即 EMPTY_RESPONSE / MALFORMED_RESPONSE / QUOTA / RATE_LIMIT / SERVER /
/// STREAM_CLOSED / TIMEOUT / TRANSPORT。**注意**：这是「策略可选项」，
/// 不是默认重试集合；默认集合见 dsh-llm/src/retry-policy.ts:19-25。
bool IsLlmRetryChoiceCode(ErrorCode code);

/// 是否属于原版默认重试集合（dsh-llm/src/retry-policy.ts:19-25
/// DEFAULT_RETRYABLE_CODES：EMPTY_RESPONSE / RATE_LIMIT / SERVER / TIMEOUT /
/// TRANSPORT）。重试实现应以此为准；其余码只有用户显式配置才重试。
bool IsLlmDefaultRetryableCode(ErrorCode code);

/// 一个错误：code + message + 可选 details（JSON 文本）。
class Status final {
 public:
  Status() = default;

  /// 构造失败状态。
  /// @param code 可机器判别的错误码。
  /// @param message 可人读的说明。
  static Status Error(ErrorCode code, std::string message) {
    return Status(code, std::move(message), std::string());
  }

  /// 构造带 details 的失败状态。
  static Status Error(ErrorCode code, std::string message, std::string details_json) {
    return Status(code, std::move(message), std::move(details_json));
  }

  /// @returns 是否成功。
  bool ok() const noexcept { return code_ == ErrorCode::kOk; }
  explicit operator bool() const noexcept { return ok(); }

  ErrorCode code() const noexcept { return code_; }
  const std::string& message() const noexcept { return message_; }
  const std::string& details() const noexcept { return details_; }

 private:
  Status(ErrorCode code, std::string message, std::string details)
      : code_(code), message_(std::move(message)), details_(std::move(details)) {}

  ErrorCode code_ = ErrorCode::kOk;
  std::string message_;
  std::string details_;
};

}  // namespace dsh
