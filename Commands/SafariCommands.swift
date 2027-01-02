import ArgumentParser

/// `imcp safari`
struct SafariCommand: ServiceCommand {
    static let serviceName = "Safari"
    static let configuration = CommandConfiguration(
        commandName: "safari",
        abstract: "Read tabs, bookmarks, reading list, and history, and open or close tabs in Safari.",
        subcommands: [
            Tabs.self,
            Open.self,
            Close.self,
            CloudTabs.self,
            CloudTabsOpen.self,
            Bookmarks.self,
            BookmarkFolders.self,
            ReadingList.self,
            ReadingListAdd.self,
            History.self,
        ]
    )

    struct Tabs: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "List open tabs in Safari.",
            discussion: """
                Examples:
                  imcp safari tabs

                Tool: safari_tabs_list
                """
        )
        static let uses = [ToolUse("safari_tabs_list")]

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall { Self.use.call() }
    }

    struct Open: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Open a URL in Safari.",
            discussion: """
                Examples:
                  imcp safari open https://example.com
                  imcp safari open https://example.com --new-window

                Tool: safari_open_url
                """
        )
        static let uses = [ToolUse("safari_open_url", ["url": "url", "new-window": "newWindow"])]

        @Argument(help: "The URL to open.")
        var url: String

        @Flag(name: .long, help: "Open in a new Safari window.")
        var newWindow = false

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["url": url, "new-window": newWindow ? true : nil])
        }
    }

    struct Close: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Close a specific tab in Safari.",
            discussion: """
                Examples:
                  imcp safari close --window-id 1 --tab-index 2 --url https://example.com

                Tool: safari_close_tab
                """
        )
        static let uses = [
            ToolUse("safari_close_tab", ["window-id": "windowID", "tab-index": "tabIndex", "url": "url"])
        ]

        @Option(name: .long, help: "The Safari window ID from `imcp safari tabs`.")
        var windowID: Int

        @Option(name: .long, help: "The 1-based tab index from `imcp safari tabs`.")
        var tabIndex: Int

        @Option(name: .long, help: "The expected URL of the tab to close.")
        var url: String

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["window-id": windowID, "tab-index": tabIndex, "url": url])
        }
    }

    struct CloudTabs: ToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "cloud-tabs",
            abstract: "List iCloud Tabs synced from your other devices.",
            discussion: """
                Examples:
                  imcp safari cloud-tabs
                  imcp safari cloud-tabs --device iPhone --query swift

                Tool: safari_cloud_tabs
                """
        )
        static let uses = [
            ToolUse(
                "safari_cloud_tabs",
                ["device": "device", "query": "query", "include-this-mac": "includeThisMac"]
            )
        ]

        @Option(name: .long, help: "Filter to one device name.")
        var device: String?

        @Option(name: .long, help: "Filter tabs by title or URL.")
        var query: String?

        @Flag(name: .long, help: "Include tabs from this Mac.")
        var includeThisMac = false

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call([
                "device": device,
                "query": query,
                "include-this-mac": includeThisMac ? true : nil,
            ])
        }
    }

    struct CloudTabsOpen: ToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "cloud-tabs-open",
            abstract: "Open iCloud Tabs from another device in Safari.",
            discussion: """
                Examples:
                  imcp safari cloud-tabs-open iPhone --new-window

                Tool: safari_cloud_tabs_open
                """
        )
        static let uses = [
            ToolUse(
                "safari_cloud_tabs_open",
                ["device": "device", "tab-id": "tabIds", "new-window": "newWindow"]
            )
        ]

        @Argument(help: "The device name whose tabs to open.")
        var device: String

        @Option(name: .long, help: "Specific tab ID to open (repeatable).")
        var tabId: [String] = []

        @Flag(name: .long, help: "Open in a new Safari window.")
        var newWindow = false

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call([
                "device": device,
                "tab-id": tabId,
                "new-window": newWindow ? true : nil,
            ])
        }
    }

    struct Bookmarks: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Search Safari bookmarks.",
            discussion: """
                Examples:
                  imcp safari bookmarks --query swift --limit 20

                Tool: safari_bookmarks_search
                """
        )
        static let uses = [
            ToolUse(
                "safari_bookmarks_search",
                [
                    "query": "query", "folder": "folder",
                    "added-after": "addedAfter", "added-before": "addedBefore",
                    "limit": "limit", "offset": "offset",
                ]
            )
        ]

        @Option(name: .long, help: "Search bookmark titles and URLs.")
        var query: String?

        @Option(name: .long, help: "Limit to a bookmark folder.")
        var folder: String?

        @Option(name: .long, help: "Only bookmarks added on or after this ISO 8601 date.")
        var addedAfter: String?

        @Option(name: .long, help: "Only bookmarks added before this ISO 8601 date.")
        var addedBefore: String?

        @Option(name: .long, help: "Maximum number of results.")
        var limit: Int?

        @Option(name: .long, help: "Number of results to skip.")
        var offset: Int?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call([
                "query": query, "folder": folder,
                "added-after": addedAfter, "added-before": addedBefore,
                "limit": limit, "offset": offset,
            ])
        }
    }

    struct BookmarkFolders: ToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "bookmark-folders",
            abstract: "List Safari bookmark folders.",
            discussion: """
                Examples:
                  imcp safari bookmark-folders

                Tool: safari_bookmark_folders
                """
        )
        static let uses = [ToolUse("safari_bookmark_folders")]

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall { Self.use.call() }
    }

    struct ReadingList: ToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "reading-list",
            abstract: "List items in Safari's Reading List.",
            discussion: """
                Examples:
                  imcp safari reading-list --unread-only --limit 20

                Tool: safari_reading_list
                """
        )
        static let uses = [
            ToolUse(
                "safari_reading_list",
                ["query": "query", "unread-only": "unreadOnly", "limit": "limit", "offset": "offset"]
            )
        ]

        @Option(name: .long, help: "Filter by title, URL, or preview text.")
        var query: String?

        @Flag(name: .long, help: "Only show unread items.")
        var unreadOnly = false

        @Option(name: .long, help: "Maximum number of results.")
        var limit: Int?

        @Option(name: .long, help: "Number of results to skip.")
        var offset: Int?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call([
                "query": query,
                "unread-only": unreadOnly ? true : nil,
                "limit": limit,
                "offset": offset,
            ])
        }
    }

    struct ReadingListAdd: ToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "reading-list-add",
            abstract: "Add a URL to Safari's Reading List.",
            discussion: """
                Examples:
                  imcp safari reading-list-add https://example.com --title "Example"

                Tool: safari_reading_list_add
                """
        )
        static let uses = [
            ToolUse(
                "safari_reading_list_add",
                ["url": "url", "title": "title", "preview-text": "previewText"]
            )
        ]

        @Argument(help: "The URL to add.")
        var url: String

        @Option(name: .long, help: "Optional title.")
        var title: String?

        @Option(name: .long, help: "Optional preview text.")
        var previewText: String?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["url": url, "title": title, "preview-text": previewText])
        }
    }

    struct History: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Search Safari browsing history.",
            discussion: """
                Examples:
                  imcp safari history --query github --limit 25

                Tool: safari_history_search
                """
        )
        static let uses = [
            ToolUse(
                "safari_history_search",
                ["query": "query", "after": "after", "before": "before", "limit": "limit", "offset": "offset"]
            )
        ]

        @Option(name: .long, help: "Search titles and URLs.")
        var query: String?

        @Option(name: .long, help: "Only visits on or after this ISO 8601 date.")
        var after: String?

        @Option(name: .long, help: "Only visits before this ISO 8601 date.")
        var before: String?

        @Option(name: .long, help: "Maximum number of results.")
        var limit: Int?

        @Option(name: .long, help: "Number of results to skip.")
        var offset: Int?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call([
                "query": query, "after": after, "before": before,
                "limit": limit, "offset": offset,
            ])
        }
    }
}
