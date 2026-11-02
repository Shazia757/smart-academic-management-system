"use client";

import * as React from "react";
import { usePathname } from "next/navigation";
import { Loader2, Sparkles } from "lucide-react";
import { cn } from "@/lib/utils";

interface LoadingState {
  isOpen: boolean;
  title: string;
  description: string;
  isNavigation: boolean;
}

interface LoadingContextType {
  isLoading: boolean;
  showLoading: (title?: string, description?: string) => void;
  hideLoading: () => void;
}

const LoadingContext = React.createContext<LoadingContextType>({
  isLoading: false,
  showLoading: () => {},
  hideLoading: () => {},
});

export function useLoading() {
  return React.useContext(LoadingContext);
}

// Global CustomEvent helpers for non-React invocation
const EVENT_SHOW_LOADING = "sams:show-loading";
const EVENT_HIDE_LOADING = "sams:hide-loading";

export function showGlobalLoading(title?: string, description?: string) {
  if (typeof window !== "undefined") {
    window.dispatchEvent(
      new CustomEvent(EVENT_SHOW_LOADING, {
        detail: { title, description },
      })
    );
  }
}

export function hideGlobalLoading() {
  if (typeof window !== "undefined") {
    window.dispatchEvent(new CustomEvent(EVENT_HIDE_LOADING));
  }
}

interface LoadingProviderProps {
  children: React.ReactNode;
}

export function LoadingProvider({ children }: LoadingProviderProps) {
  const [state, setState] = React.useState<LoadingState>({
    isOpen: false,
    title: "Loading...",
    description: "Please wait while we prepare your view.",
    isNavigation: false,
  });

  const pathname = usePathname();
  const timeoutRef = React.useRef<NodeJS.Timeout | null>(null);

  // Manual show
  const showLoading = React.useCallback((title = "Loading...", description = "Please wait while we process your request.") => {
    if (timeoutRef.current) clearTimeout(timeoutRef.current);
    setState({
      isOpen: true,
      title,
      description,
      isNavigation: false,
    });
  }, []);

  // Manual hide
  const hideLoading = React.useCallback(() => {
    if (timeoutRef.current) clearTimeout(timeoutRef.current);
    setState((prev) => ({ ...prev, isOpen: false }));
  }, []);

  // Show triggered by page navigation
  const triggerNavigationLoading = React.useCallback(() => {
    if (timeoutRef.current) clearTimeout(timeoutRef.current);
    setState({
      isOpen: true,
      title: "Navigating...",
      description: "Loading requested page. Please hold on.",
      isNavigation: true,
    });

    // Safety timeout: auto-hide after 8 seconds in case navigation is cancelled or fails
    timeoutRef.current = setTimeout(() => {
      setState((prev) => (prev.isNavigation ? { ...prev, isOpen: false } : prev));
    }, 8000);
  }, []);

  // Listen to pathname changes to dismiss navigation loading
  React.useEffect(() => {
    // When the path changes, wait a minimal moment for the component to render, then close
    const timer = setTimeout(() => {
      setState((prev) => (prev.isNavigation ? { ...prev, isOpen: false } : prev));
    }, 150);

    return () => clearTimeout(timer);
  }, [pathname]);

  // Intercept link clicks across the application to trigger loading
  React.useEffect(() => {
    const handleDocumentClick = (e: MouseEvent) => {
      // Ignore if event was prevented or not a primary left click
      if (e.defaultPrevented || e.button !== 0) return;
      // Ignore if modifier keys are pressed (open in new tab/window)
      if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;

      const anchor = (e.target as Element | null)?.closest("a");
      if (!anchor) return;

      const href = anchor.getAttribute("href");
      if (!href) return;

      // Ignore external protocols, downloads, target="_blank", or hash jumps
      if (
        anchor.target === "_blank" ||
        anchor.hasAttribute("download") ||
        href.startsWith("mailto:") ||
        href.startsWith("tel:") ||
        href.startsWith("javascript:") ||
        href.startsWith("#")
      ) {
        return;
      }

      try {
        const targetUrl = new URL(href, window.location.href);

        // Ignore external domains
        if (targetUrl.origin !== window.location.origin) return;

        // If it's the exact same pathname and search params, it's not a page change
        if (
          targetUrl.pathname === window.location.pathname &&
          targetUrl.search === window.location.search
        ) {
          return;
        }

        // Valid internal page navigation detected!
        triggerNavigationLoading();
      } catch {
        // Ignore invalid URL strings
      }
    };

    const handlePopState = () => {
      triggerNavigationLoading();
    };

    // Listen to global events for programmatic non-React loading
    const handleCustomShow = (event: Event) => {
      const detail = (event as CustomEvent).detail || {};
      showLoading(detail.title || "Processing...", detail.description || "Please wait a moment.");
    };

    const handleCustomHide = () => {
      hideLoading();
    };

    document.addEventListener("click", handleDocumentClick, true);
    window.addEventListener("popstate", handlePopState);
    window.addEventListener(EVENT_SHOW_LOADING, handleCustomShow);
    window.addEventListener(EVENT_HIDE_LOADING, handleCustomHide);

    return () => {
      document.removeEventListener("click", handleDocumentClick, true);
      window.removeEventListener("popstate", handlePopState);
      window.removeEventListener(EVENT_SHOW_LOADING, handleCustomShow);
      window.removeEventListener(EVENT_HIDE_LOADING, handleCustomHide);
      if (timeoutRef.current) clearTimeout(timeoutRef.current);
    };
  }, [triggerNavigationLoading, showLoading, hideLoading]);

  const contextValue = React.useMemo(
    () => ({
      isLoading: state.isOpen,
      showLoading,
      hideLoading,
    }),
    [state.isOpen, showLoading, hideLoading]
  );

  return (
    <LoadingContext.Provider value={contextValue}>
      {children}
      {state.isOpen && (
        <LoadingPopupModal
          title={state.title}
          description={state.description}
        />
      )}
    </LoadingContext.Provider>
  );
}

interface LoadingPopupModalProps {
  title: string;
  description: string;
}

function LoadingPopupModal({ title, description }: LoadingPopupModalProps) {
  return (
    <div
      role="status"
      aria-live="polite"
      aria-modal="true"
      className="fixed inset-0 z-[99999] flex items-center justify-center p-4 select-none pointer-events-auto"
    >
      {/* Blurred Backdrop */}
      <div className="fixed inset-0 bg-background/60 backdrop-blur-md transition-opacity animate-in fade-in duration-200" />

      {/* Modern Glassmorphism Popup Box */}
      <div
        className={cn(
          "relative z-10 w-full max-w-sm rounded-2xl p-6 text-center shadow-2xl",
          "bg-card/95 border border-border/80 backdrop-blur-xl",
          "animate-in fade-in zoom-in-95 duration-200"
        )}
      >
        {/* Animated Glow Halo */}
        <div className="absolute -top-12 left-1/2 -translate-x-1/2 w-32 h-32 bg-primary/20 rounded-full blur-2xl pointer-events-none" />

        {/* Spinner Graphic */}
        <div className="relative mx-auto mb-4 flex h-16 w-16 items-center justify-center">
          {/* Subtle outer pulsing ring */}
          <div className="absolute inset-0 rounded-full border-2 border-primary/20 animate-ping opacity-30" />
          {/* Spinning ring */}
          <Loader2 className="h-10 w-10 animate-spin text-primary stroke-[2.25]" />
          {/* Center accent */}
          <div className="absolute h-3 w-3 rounded-full bg-primary/30 flex items-center justify-center">
            <div className="h-1.5 w-1.5 rounded-full bg-primary" />
          </div>
        </div>

        {/* Title */}
        <h3 className="text-lg font-semibold tracking-tight text-foreground flex items-center justify-center gap-1.5">
          <span>{title}</span>
          <Sparkles className="h-3.5 w-3.5 text-primary animate-pulse" />
        </h3>

        {/* Subtitle / Description */}
        <p className="mt-1.5 text-xs text-muted-foreground leading-relaxed max-w-[280px] mx-auto">
          {description}
        </p>

        {/* Subtle dynamic progress indicator line */}
        <div className="mt-5 h-1 w-full bg-muted/60 overflow-hidden rounded-full">
          <div className="h-full bg-primary rounded-full animate-indeterminate" />
        </div>
      </div>
    </div>
  );
}
