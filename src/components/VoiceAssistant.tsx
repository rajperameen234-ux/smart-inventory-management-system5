import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { ConversationProvider, useConversation } from "@elevenlabs/react";
import { supabase } from "../supabase";
import { CloseIcon, SparkIcon, TrashIcon } from "./Icon";
import { useToast } from "./Toast";

type ChatRole = "user" | "assistant";
type SessionKind = "text" | "voice";

type ChatMessage = {
  id: string;
  role: ChatRole;
  text: string;
};

type SessionResponse = {
  signedUrl?: unknown;
  conversationId?: unknown;
};

const ASSISTANT_NAME = "Inventory AI Assistant";
const WELCOME_MESSAGE =
  "Hi! I'm your Inventory AI Assistant. Ask me about stock, sales, dues, profit, customers, or suppliers. I can read your business data, but I cannot change it.";
const SUGGESTED_PROMPTS = [
  "What is low in stock?",
  "How much did I sell today?",
  "Who owes me money?",
  "What is my profit this month?",
];
const MAX_CONTEXT_MESSAGES = 16;
const MAX_CONTEXT_CHARS = 6000;

let messageSequence = 0;

function nextMessageId(): string {
  messageSequence += 1;
  return `assistant-message-${Date.now()}-${messageSequence}`;
}

function createWelcomeMessage(): ChatMessage {
  return {
    id: nextMessageId(),
    role: "assistant",
    text: WELCOME_MESSAGE,
  };
}

function buildSessionContext(messages: ChatMessage[]): string | null {
  if (messages.length <= 1) return null;

  const lines = messages
    .slice(-MAX_CONTEXT_MESSAGES)
    .map(
      (message) =>
        `${message.role === "user" ? "User" : "Assistant"}: ${message.text}`,
    );
  const history = lines.join("\n").slice(-MAX_CONTEXT_CHARS);

  return `Prior conversation context for continuity:\n${history}`;
}

function MicrophoneIcon({ muted = false }: { muted?: boolean }) {
  return (
    <svg
      width={18}
      height={18}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={2}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M12 2a3 3 0 0 0-3 3v7a3 3 0 0 0 6 0V5a3 3 0 0 0-3-3Z" />
      <path d="M19 10v2a7 7 0 0 1-14 0v-2" />
      <path d="M12 19v3" />
      {muted ? <path d="m3 3 18 18" /> : null}
    </svg>
  );
}

function SendIcon() {
  return (
    <svg
      width={18}
      height={18}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={2}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="m22 2-7 20-4-9-9-4Z" />
      <path d="M22 2 11 13" />
    </svg>
  );
}

function StopIcon() {
  return (
    <svg
      width={16}
      height={16}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={2}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <rect x="6" y="6" width="12" height="12" rx="2" />
    </svg>
  );
}

function VoiceWave() {
  return (
    <span className="inventory-assistant-wave" aria-hidden="true">
      <i />
      <i />
      <i />
      <i />
      <i />
    </span>
  );
}

function InventoryAssistantConversation() {
  const toast = useToast();

  const [open, setOpen] = useState(false);
  const [starting, setStarting] = useState(false);
  const [errorText, setErrorText] = useState<string | null>(null);
  const [messages, setMessages] = useState<ChatMessage[]>(() => [
    createWelcomeMessage(),
  ]);
  const [draft, setDraft] = useState("");
  const [typing, setTyping] = useState(false);
  const [sessionKind, setSessionKind] = useState<SessionKind | null>(null);

  const conversationIdRef = useRef<string | null>(null);
  const sessionKindRef = useRef<SessionKind | null>(null);
  const pendingTextsRef = useRef<string[]>([]);
  const nextTextRef = useRef<string | null>(null);
  const nextContextRef = useRef<string | null>(null);
  const queuedKindRef = useRef<SessionKind | null>(null);
  const startingRef = useRef(false);
  const startingKindRef = useRef<SessionKind | null>(null);
  const lastSentRef = useRef<{ text: string; at: number } | null>(null);
  const cancelledRef = useRef(false);
  const disposedRef = useRef(false);
  const seenEventIdsRef = useRef<Set<string>>(new Set());
  const listRef = useRef<HTMLDivElement | null>(null);
  const inputRef = useRef<HTMLTextAreaElement | null>(null);
  const endSessionRef = useRef<() => void>(() => {});
  const startSessionRef = useRef<(kind: SessionKind, initialText?: string) => void>(
    () => {},
  );
  const sendUserMessageRef = useRef<(text: string) => void>(() => {});
  const sendContextualUpdateRef = useRef<(text: string) => void>(() => {});

  const bindConversation = useCallback((id: string | null) => {
    conversationIdRef.current = id;
  }, []);

  const revokeSession = useCallback(async (id: string) => {
    try {
      await supabase.functions.invoke("elevenlabs-session", {
        method: "DELETE",
        body: { conversationId: id },
      });
    } catch {
      // Expiry in voice_sessions is the final backstop.
    }
  }, []);

  const revokeSessionRef = useRef(revokeSession);

  useLayoutEffect(() => {
    revokeSessionRef.current = revokeSession;
  }, [revokeSession]);

  const appendMessage = useCallback((role: ChatRole, text: string) => {
    const trimmed = text.trim();

    if (!trimmed) return;

    setMessages((current) => [
      ...current,
      { id: nextMessageId(), role, text: trimmed },
    ]);
  }, []);

  const markPendingDelivered = useCallback((text: string) => {
    const queue = pendingTextsRef.current;
    const index = queue.indexOf(text);

    if (index >= 0) queue.splice(index, 1);
  }, []);

  const conversation = useConversation({
    onConnect: ({ conversationId: actualId }) => {
      if (disposedRef.current) return;

      const boundId = conversationIdRef.current;

      if (!boundId) {
        nextContextRef.current = null;
        endSessionRef.current();
        return;
      }

      if (!actualId || boundId !== actualId) {
        const message =
          "The assistant session could not be matched to your account. Please try again.";

        setErrorText(message);
        toast.error(ASSISTANT_NAME, message);

        nextContextRef.current = null;
        conversationIdRef.current = null;
        endSessionRef.current();
        void revokeSession(boundId);
        return;
      }

      setErrorText(null);
      setStarting(false);
      startingRef.current = false;

      const context = nextContextRef.current;
      const pending = nextTextRef.current;

      nextContextRef.current = null;
      nextTextRef.current = null;

      if (context) {
        sendContextualUpdateRef.current(context);
      }

      if (pending) {
        sendUserMessageRef.current(pending);
      }
    },
    onDisconnect: () => {
      if (disposedRef.current) return;

      const boundId = conversationIdRef.current;

      bindConversation(null);
      sessionKindRef.current = null;
      setSessionKind(null);
      setStarting(false);
      setTyping(false);
      startingRef.current = false;
      startingKindRef.current = null;
      nextTextRef.current = null;
      nextContextRef.current = null;
      pendingTextsRef.current = [];
      seenEventIdsRef.current.clear();
      lastSentRef.current = null;

      if (boundId) void revokeSession(boundId);

      const queued = queuedKindRef.current;
      queuedKindRef.current = null;

      if (!cancelledRef.current && !queued) {
        setErrorText(
          (current) =>
            current ??
            "The assistant disconnected. Please try again.",
        );
      }

      if (queued) {
        window.setTimeout(() => {
          if (!disposedRef.current) startSessionRef.current(queued);
        }, 0);
      }
    },
    onError: (message) => {
      if (disposedRef.current) return;

      const text = message || "The assistant connection failed.";

      setErrorText(text);
      setTyping(false);
      toast.error(ASSISTANT_NAME, text);

      const boundId = conversationIdRef.current;

      queuedKindRef.current = null;
      cancelledRef.current = true;
      nextTextRef.current = null;
      nextContextRef.current = null;
      pendingTextsRef.current = [];
      seenEventIdsRef.current.clear();
      lastSentRef.current = null;
      bindConversation(null);
      sessionKindRef.current = null;
      setSessionKind(null);
      startingRef.current = false;
      startingKindRef.current = null;
      setStarting(false);

      if (boundId) void revokeSession(boundId);

      endSessionRef.current();
    },
    onMessage: ({ message, role, event_id }) => {
      if (disposedRef.current) return;

      const text = typeof message === "string" ? message.trim() : "";

      if (!text) return;

      if (typeof event_id === "number") {
        const eventKey = `${role}:${event_id}`;

        if (seenEventIdsRef.current.has(eventKey)) return;
        seenEventIdsRef.current.add(eventKey);
      }

      setTyping(false);

      if (role === "user") {
        const queue = pendingTextsRef.current;

        if (queue.includes(text)) {
          markPendingDelivered(text);
          return;
        }
      }

      appendMessage(role === "user" ? "user" : "assistant", text);
    },
    onAgentTyping: ({ is_typing }) => {
      if (!disposedRef.current) setTyping(is_typing);
    },
  });

  useLayoutEffect(() => {
    endSessionRef.current = conversation.endSession;
    sendUserMessageRef.current = conversation.sendUserMessage;
    sendContextualUpdateRef.current = conversation.sendContextualUpdate;
  }, [
    conversation.endSession,
    conversation.sendContextualUpdate,
    conversation.sendUserMessage,
  ]);

  useEffect(() => {
    disposedRef.current = false;

    return () => {
      disposedRef.current = true;
      cancelledRef.current = true;

      const boundId = conversationIdRef.current;

      conversationIdRef.current = null;
      endSessionRef.current();

      if (boundId) void revokeSessionRef.current(boundId);
    };
  }, []);

  useEffect(() => {
    if (!open) return;
    inputRef.current?.focus();
  }, [open]);

  useEffect(() => {
    if (!open) return;

    const list = listRef.current;

    if (list) list.scrollTop = list.scrollHeight;
  }, [messages, typing, open]);

  const startSession = useCallback(
    async (kind: SessionKind, initialText?: string) => {
      if (startingRef.current) return;

      if (
        conversation.status === "connected" ||
        conversation.status === "connecting"
      ) {
        if (sessionKindRef.current === kind) return;

        queuedKindRef.current = kind;
        cancelledRef.current = true;
        conversation.endSession();
        return;
      }

      startingRef.current = true;
      startingKindRef.current = kind;
      cancelledRef.current = false;
      queuedKindRef.current = null;
      setStarting(true);
      setOpen(true);
      setErrorText(null);
      nextContextRef.current = buildSessionContext(messages);

      let boundId: string | null = null;

      if (initialText) {
        pendingTextsRef.current.push(initialText);
        appendMessage("user", initialText);
        setTyping(true);
        nextTextRef.current = initialText;
      }

      try {
        const { data, error } = await supabase.functions.invoke<SessionResponse>(
          "elevenlabs-session",
          { method: "POST" },
        );

        if (error) {
          throw new Error(error.message || "Could not create an assistant session.");
        }

        const signedUrl =
          typeof data?.signedUrl === "string" ? data.signedUrl : "";
        const id =
          typeof data?.conversationId === "string" ? data.conversationId : "";

        if (!signedUrl || !id) {
          throw new Error("The assistant session response was incomplete.");
        }

        boundId = id;
        bindConversation(id);
        sessionKindRef.current = kind;
        setSessionKind(kind);

        if (disposedRef.current || cancelledRef.current) {
          bindConversation(null);
          sessionKindRef.current = null;
          setSessionKind(null);
          nextTextRef.current = null;
          nextContextRef.current = null;
          void revokeSession(id);
          return;
        }

        if (kind === "voice") {
          if (!navigator.mediaDevices?.getUserMedia) {
            throw new Error("This browser does not support microphone access.");
          }

          const stream = await navigator.mediaDevices.getUserMedia({
            audio: true,
          });

          stream.getTracks().forEach((track) => track.stop());

          if (disposedRef.current || cancelledRef.current) {
            bindConversation(null);
            sessionKindRef.current = null;
            setSessionKind(null);
            nextTextRef.current = null;
            void revokeSession(id);
            return;
          }
        }

        await conversation.startSession({
          signedUrl,
          connectionType: "websocket",
          textOnly: kind === "text",
          stripAudioTags: true,
        });

        if (disposedRef.current || cancelledRef.current) {
          conversation.endSession();
          bindConversation(null);
          sessionKindRef.current = null;
          setSessionKind(null);
          nextTextRef.current = null;
          nextContextRef.current = null;
          void revokeSession(id);
        }
      } catch (error) {
        if (!disposedRef.current && !cancelledRef.current) {
          const message =
            error instanceof Error
              ? error.message
              : "Could not start the assistant.";

          setErrorText(message);
          setTyping(false);
          toast.error(ASSISTANT_NAME, message);
        }

        nextTextRef.current = null;
        nextContextRef.current = null;
        lastSentRef.current = null;

        if (initialText) {
          pendingTextsRef.current = pendingTextsRef.current.filter(
            (value) => value !== initialText,
          );
          setMessages((current) => {
            const index = [...current]
              .reverse()
              .findIndex(
                (item) => item.role === "user" && item.text === initialText,
              );

            if (index < 0) return current;

            const removeAt = current.length - 1 - index;

            return current.filter((_, position) => position !== removeAt);
          });
        }

        if (boundId) {
          bindConversation(null);
          sessionKindRef.current = null;
          setSessionKind(null);
          void revokeSession(boundId);
        }
      } finally {
        startingRef.current = false;
        startingKindRef.current = null;
        if (!disposedRef.current) {
          setStarting(false);
          setTyping(false);
        }
      }
    },
    [
      appendMessage,
      bindConversation,
      conversation,
      messages,
      revokeSession,
      toast,
    ],
  );

  useLayoutEffect(() => {
    startSessionRef.current = (kind, initialText) => {
      void startSession(kind, initialText);
    };
  }, [startSession]);

  const sendText = useCallback(
    (raw?: string) => {
      const text = (raw ?? draft).trim();

      if (!text || startingRef.current) return;

      const connected =
        conversation.status === "connected" &&
        sessionKindRef.current !== null;

      if (
        !connected &&
        (conversation.status === "connecting" ||
          sessionKindRef.current !== null)
      ) {
        return;
      }

      const now = Date.now();
      const last = lastSentRef.current;

      if (last && last.text === text && now - last.at < 600) return;

      lastSentRef.current = { text, at: now };
      setDraft("");

      if (connected) {
        pendingTextsRef.current.push(text);
        appendMessage("user", text);
        setTyping(true);
        conversation.sendUserMessage(text);
        return;
      }

      void startSession("text", text);
    },
    [appendMessage, conversation, draft, startSession],
  );

  const handleVoice = useCallback(() => {
    if (startingRef.current) return;

    if (
      sessionKindRef.current === "voice" &&
      conversation.status === "connected"
    ) {
      conversation.setMuted(!conversation.isMuted);
      return;
    }

    if (
      sideSessionActive(conversation.status) ||
      sessionKindRef.current !== null
    ) {
      queuedKindRef.current = "voice";
      cancelledRef.current = true;
      conversation.endSession();
      return;
    }

    void startSession("voice");
  }, [conversation, startSession]);

  const stopSession = useCallback(() => {
    cancelledRef.current = true;
    queuedKindRef.current = null;
    conversation.endSession();

    const id = conversationIdRef.current;

    bindConversation(null);
    sessionKindRef.current = null;
    setSessionKind(null);
    setStarting(false);
    setTyping(false);
    setErrorText(null);
    startingRef.current = false;
    startingKindRef.current = null;
    nextTextRef.current = null;
    nextContextRef.current = null;
    pendingTextsRef.current = [];
    seenEventIdsRef.current.clear();
    lastSentRef.current = null;

    if (id) void revokeSession(id);
  }, [bindConversation, conversation, revokeSession]);

  const clearChat = useCallback(() => {
    stopSession();
    pendingTextsRef.current = [];
    seenEventIdsRef.current.clear();
    lastSentRef.current = null;
    setMessages([createWelcomeMessage()]);
    setDraft("");
    setErrorText(null);
    setTyping(false);
  }, [stopSession]);

  const closePanel = useCallback(() => {
    if (
      sessionKindRef.current === "voice" ||
      startingKindRef.current === "voice" ||
      queuedKindRef.current === "voice"
    ) {
      stopSession();
    }

    setOpen(false);
  }, [stopSession]);

  const sessionActive =
    sessionKind !== null ||
    starting ||
    conversation.status === "connecting" ||
    conversation.status === "connected";

  const statusText = starting
    ? "Preparing your assistant…"
    : conversation.status === "connecting"
      ? "Connecting…"
      : conversation.status === "connected"
        ? sessionKind === "voice"
          ? conversation.isSpeaking
            ? "Assistant is speaking"
            : conversation.isListening
              ? "Listening"
              : "Voice connected"
          : "Online"
        : conversation.status === "error"
          ? "Connection failed"
          : errorText
            ? "Not connected"
            : "Ready to help";

  const suggestionsVisible = messages.length === 1 && !sessionActive;

  return (
    <div className="inventory-assistant">
      {open ? (
        <div
          className="inventory-assistant-panel"
          role="dialog"
          aria-label={ASSISTANT_NAME}
        >
          <div className="inventory-assistant-head">
            <div className="inventory-assistant-identity">
              <span className="inventory-assistant-avatar" aria-hidden="true">
                <SparkIcon size={18} />
              </span>

              <div>
                <strong>{ASSISTANT_NAME}</strong>
                <span>Read-only business intelligence</span>
              </div>
            </div>

            <div className="inventory-assistant-head-actions">
              <button
                type="button"
                className="icon-btn"
                aria-label="Clear conversation"
                title="Clear conversation"
                onClick={clearChat}
              >
                <TrashIcon size={15} />
              </button>

              <button
                type="button"
                className="icon-btn"
                aria-label="Close assistant"
                title="Close assistant"
                onClick={closePanel}
              >
                <CloseIcon size={16} />
              </button>
            </div>
          </div>

          <div
            className={`inventory-assistant-status${
              sessionActive ? " is-active" : ""
            }${conversation.status === "error" ? " is-error" : ""}`}
            aria-live="polite"
          >
            <span className="inventory-assistant-dot" />
            <span>{statusText}</span>
            {conversation.status === "connected" && sessionKind === "voice" ? (
              <VoiceWave />
            ) : null}
          </div>

          {errorText && conversation.status !== "connected" ? (
            <p className="inventory-assistant-error" role="alert">
              {errorText}
            </p>
          ) : null}

          <div
            className="inventory-assistant-messages"
            ref={listRef}
            role="log"
            aria-live="polite"
            aria-relevant="additions"
          >
            {messages.map((message) => (
              <div
                key={message.id}
                className={`inventory-assistant-message is-${message.role}`}
              >
                {message.role === "assistant" ? (
                  <span
                    className="inventory-assistant-message-avatar"
                    aria-hidden="true"
                  >
                    <SparkIcon size={14} />
                  </span>
                ) : null}

                <div className="inventory-assistant-bubble">{message.text}</div>
              </div>
            ))}

            {typing ? (
              <div className="inventory-assistant-message is-assistant">
                <span
                  className="inventory-assistant-message-avatar"
                  aria-hidden="true"
                >
                  <SparkIcon size={14} />
                </span>

                <div
                  className="inventory-assistant-bubble inventory-assistant-typing"
                  aria-label="Assistant is typing"
                >
                  <i />
                  <i />
                  <i />
                </div>
              </div>
            ) : null}
          </div>

          {suggestionsVisible ? (
            <div className="inventory-assistant-suggestions">
              {SUGGESTED_PROMPTS.map((prompt) => (
                <button
                  key={prompt}
                  type="button"
                  className="inventory-assistant-suggestion"
                  onClick={() => sendText(prompt)}
                >
                  {prompt}
                </button>
              ))}
            </div>
          ) : null}

          <form
            className="inventory-assistant-compose"
            onSubmit={(event) => {
              event.preventDefault();
              sendText();
            }}
          >
            <textarea
              ref={inputRef}
              className="inventory-assistant-input"
              rows={1}
              placeholder="Ask about stock, sales, dues, profit…"
              aria-label="Message the inventory assistant"
              value={draft}
              onChange={(event) => setDraft(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === "Enter" && !event.shiftKey) {
                  event.preventDefault();
                  sendText();
                }
              }}
              disabled={starting || conversation.status === "connecting"}
            />

            <div className="inventory-assistant-compose-actions">
              <button
                type="button"
                className={`inventory-assistant-icon-button${
                  sessionKind === "voice" && !conversation.isMuted
                    ? " is-live"
                    : ""
                }`}
                aria-label={
                  sessionKind === "voice"
                    ? conversation.isMuted
                      ? "Unmute microphone"
                      : "Mute microphone"
                    : "Start voice conversation"
                }
                title={
                  sessionKind === "voice"
                    ? conversation.isMuted
                      ? "Unmute microphone"
                      : "Mute microphone"
                    : "Start voice conversation"
                }
                onClick={handleVoice}
                disabled={starting || conversation.status === "connecting"}
              >
                <MicrophoneIcon
                  muted={sessionKind === "voice" && conversation.isMuted}
                />
              </button>

              {sessionKind === "voice" && conversation.status === "connected" ? (
                <button
                  type="button"
                  className="inventory-assistant-icon-button is-stop"
                  aria-label="Stop voice conversation"
                  title="Stop voice conversation"
                  onClick={stopSession}
                >
                  <StopIcon />
                </button>
              ) : null}

              <button
                type="submit"
                className="inventory-assistant-send"
                aria-label="Send message"
                title="Send message"
                disabled={
                  !draft.trim() ||
                  starting ||
                  conversation.status === "connecting"
                }
              >
                <SendIcon />
              </button>
            </div>
          </form>
        </div>
      ) : null}

      <button
        type="button"
        className={`inventory-assistant-fab${
          sessionActive ? " is-active" : ""
        }${conversation.isSpeaking ? " is-speaking" : ""}`}
        aria-label={
          open ? `Close ${ASSISTANT_NAME}` : `Open ${ASSISTANT_NAME}`
        }
        aria-expanded={open}
        onClick={() => {
          if (open) {
            closePanel();
          } else {
            setOpen(true);
          }
        }}
      >
        <SparkIcon size={24} />
      </button>
    </div>
  );
}

function sideSessionActive(status: string): boolean {
  return status === "connecting" || status === "connected";
}

export default function VoiceAssistant() {
  return (
    <ConversationProvider>
      <InventoryAssistantConversation />
    </ConversationProvider>
  );
}
