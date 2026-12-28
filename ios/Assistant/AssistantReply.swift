import SwiftUI

enum ReplyBlock {
    case prose(String)
    case table(ReplyTable)

    // Keep the original line breaks in prose. Only give complete table candidates
    // to Foundation's block parser, which otherwise folds adjacent lines together.
    static func parse(_ text: String) -> [ReplyBlock] {
        guard text.contains("|"), text.contains("-") else { return [.prose(text)] }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var blocks: [ReplyBlock] = []
        var start = 0
        var index = 0
        var fence: Substring?
        while index < lines.count {
            let line = lines[index].drop(while: \.isWhitespace)
            if let open = fence {
                if line.hasPrefix(open), line.allSatisfy({ $0 == open.first || $0.isWhitespace }) {
                    fence = nil
                }
            } else if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = line.prefix(while: { $0 == line.first })
            } else if line.contains("|"), index + 1 < lines.count,
                      lines[index + 1].contains("-"),
                      lines[index + 1].allSatisfy({ $0.isWhitespace || "|:-".contains($0) }) {
                var end = index + 2
                while end < lines.count && lines[end].contains("|") { end += 1 }
                if let table = ReplyTable(markdown: lines[index..<end].joined(separator: "\n")) {
                    let before = lines[start..<index].joined(separator: "\n").trimmingCharacters(in: .newlines)
                    if !before.isEmpty { blocks.append(.prose(before)) }
                    blocks.append(.table(table))
                    start = end
                    index = end
                    continue
                }
            }
            index += 1
        }
        guard !blocks.isEmpty else { return [.prose(text)] }
        let after = lines[start...].joined(separator: "\n").trimmingCharacters(in: .newlines)
        if !after.isEmpty { blocks.append(.prose(after)) }
        return blocks
    }
}

struct ReplyTable {
    let columns: [PresentationIntent.TableColumn]
    let rows: [[AttributedString]]

    init?(markdown: String) {
        guard let parsed = try? AttributedString(markdown: markdown),
              case .table(let columns) = parsed.runs.first?.presentationIntent?.components.last?.kind
        else { return nil }
        self.columns = columns
        var rows: [[AttributedString]] = []
        for (intent, range) in parsed.runs[\.presentationIntent] {
            guard let parts = intent?.components, parts.count == 3,
                  case .tableCell(let column) = parts[0].kind, columns.indices.contains(column)
            else { return nil }
            let row: Int
            switch parts[1].kind {
            case .tableHeaderRow: row = 0
            case .tableRow(let number): row = number
            default: return nil
            }
            // Empty cells have no attributed run. Keep their places in the grid.
            while rows.count <= row {
                rows.append(Array(repeating: AttributedString(), count: columns.count))
            }
            rows[row][column] = AttributedString(parsed[range])
        }
        self.rows = rows
    }
}

struct AssistantReply: View {
    let text: String
    let palette: Palette

    var body: some View {
        let blocks = ReplyBlock.parse(text)
        VStack(alignment: .leading, spacing: 14) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .prose(let paragraph):
                    Text(inlineMarkdown(paragraph)).font(.body).lineSpacing(5)
                        .padding(.leading, 32).padding(.trailing, 12)
                case .table(let table):
                    ReplyTableView(table: table, palette: palette)
                        // Use the message gutters. Leave room above a leading table for the bunny.
                        .padding(.horizontal, -8)
                        .padding(.top, index == 0 ? 32 : 0)
                }
            }
        }
    }
}

private struct ReplyTableView: View {
    let table: ReplyTable
    let palette: Palette
    @ScaledMetric(relativeTo: .subheadline) private var minimumColumn: CGFloat = 84
    @ScaledMetric(relativeTo: .subheadline) private var columnLimit: CGFloat = 210
    @State private var width: CGFloat = 0

    var body: some View {
        Group {
            if table.columns.count <= 2 || width >= minimumColumn * CGFloat(table.columns.count) {
                grid(fitted: true)
            } else {
                ScrollView(.horizontal) { grid(fitted: false) }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .scrollIndicatorsFlash(onAppear: true)
                    .accessibilityIdentifier("Reply table")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private func grid(fitted: Bool) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(table.rows.indices, id: \.self) { row in
                if row > 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                GridRow {
                    ForEach(table.columns.indices, id: \.self) { column in
                        let alignment = table.columns[column].alignment
                        let horizontal: HorizontalAlignment = alignment == .right ? .trailing : alignment == .center ? .center : .leading
                        let cell = Text(table.rows[row][column])
                            .fontWeight(row == 0 ? .semibold : nil)
                            .multilineTextAlignment(alignment == .right ? .trailing : alignment == .center ? .center : .leading)
                        Group {
                            if fitted {
                                cell.fixedSize(horizontal: false, vertical: true)
                            } else {
                                WrappingCell(limit: columnLimit) { cell }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: row == 0 ? .infinity : nil,
                               alignment: Alignment(horizontal: horizontal, vertical: .top))
                        .padding(9)
                    }
                }
                .background(row == 0 ? palette.surface : Color.clear)
            }
        }
        .font(.subheadline.monospacedDigit())
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.line, lineWidth: 1))
    }
}

// Grid asks for the ideal height before assigning column widths. Measure the
// wrapped text at the same width used to draw it so every line fits the row.
private struct WrappingCell: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(ProposedViewSize(width: limit, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
