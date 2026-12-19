import SwiftUI
import UIKit

@MainActor
struct LogView: View {
    @EnvironmentObject var log: AppLog

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if log.entries.isEmpty {
                        Text("暂无日志")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding()
                    }
                    ForEach(log.entries) { entry in
                        Text(entry.text)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(entry.isError ? .red : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .navigationTitle("日志")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("复制") {
                        UIPasteboard.general.string = log.joinedText
                    }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("清空") {
                        log.clear()
                    }
                }
            }
        }
    }
}
