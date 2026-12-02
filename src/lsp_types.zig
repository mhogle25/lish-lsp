//! The LSP messages lish-lsp and folio-lsp send, written with std.json. Field names
//! are LSP's own camelCase, so each struct reads one-to-one against the spec.

const std = @import("std");
const diagnostics = @import("diagnostics.zig");

pub const TEXT_DOCUMENT_SYNC_FULL = 1;
pub const INSERT_TEXT_FORMAT_SNIPPET = 2;
pub const SYMBOL_KIND_FUNCTION = 12;

/// The LSP `CompletionItemKind` values the servers send.
pub const COMPLETION_KIND_FUNCTION = 3;
pub const COMPLETION_KIND_VARIABLE = 6;
pub const COMPLETION_KIND_KEYWORD = 14;

pub const Position = diagnostics.Position;

pub const Range = struct {
    start: Position,
    end: Position,
};

pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub const MarkupContent = struct {
    kind: []const u8 = "markdown",
    value: []const u8,
};

pub const Hover = struct {
    contents: MarkupContent,
    range: Range,
};

pub const TextEdit = struct {
    range: Range,
    newText: []const u8,
};

pub const CompletionItem = struct {
    label: []const u8,
    kind: u32,
    insertTextFormat: u32 = INSERT_TEXT_FORMAT_SNIPPET,
    detail: []const u8,
    documentation: []const u8,
    textEdit: TextEdit,
};

pub const Diagnostic = struct {
    range: Range,
    severity: u8,
    source: []const u8,
    message: []const u8,
};

pub const PublishDiagnosticsParams = struct {
    uri: []const u8,
    /// Left out when the editor sent no version.
    version: ?i64,
    diagnostics: []const Diagnostic,
};

pub const ParameterInformation = struct {
    label: []const u8,
};

pub const SignatureInformation = struct {
    label: []const u8,
    parameters: []const ParameterInformation,
};

pub const SignatureHelp = struct {
    signatures: []const SignatureInformation,
    activeSignature: u32 = 0,
    activeParameter: u32,
};

pub const SemanticTokens = struct {
    data: []const u32,
};

pub const DocumentSymbol = struct {
    name: []const u8,
    kind: u32,
    range: Range,
    selectionRange: Range,
};

pub const WorkspaceEdit = struct {
    changes: std.json.ArrayHashMap([]const TextEdit),
};

pub const InitializeResult = struct {
    capabilities: ServerCapabilities,
    serverInfo: ServerInfo,
};

pub const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
};

/// Unset (null) capabilities are left out of the message.
pub const ServerCapabilities = struct {
    textDocumentSync: u32 = TEXT_DOCUMENT_SYNC_FULL,
    positionEncoding: ?[]const u8 = null,
    semanticTokensProvider: ?SemanticTokensOptions = null,
    completionProvider: ?CompletionOptions = null,
    hoverProvider: ?bool = null,
    definitionProvider: ?bool = null,
    referencesProvider: ?bool = null,
    documentSymbolProvider: ?bool = null,
    renameProvider: ?bool = null,
    signatureHelpProvider: ?SignatureHelpOptions = null,
};

pub const SemanticTokensOptions = struct {
    legend: SemanticTokensLegend,
    full: bool = true,
};

pub const SemanticTokensLegend = struct {
    tokenTypes: []const []const u8,
    tokenModifiers: []const []const u8,
};

pub const CompletionOptions = struct {
    triggerCharacters: ?[]const []const u8 = null,
};

pub const SignatureHelpOptions = struct {
    triggerCharacters: []const []const u8,
    retriggerCharacters: []const []const u8,
};
