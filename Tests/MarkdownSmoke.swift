import Foundation

@main
struct MarkdownSmoke {
    static func main() {
        let response = """
        # Сводка

        | Город | Расходы | Линия |
        | :--- | ---: | :---: |
        | Тверь | **150 ₽** | `x|y` |
        | Санкт\\|Петербург | 190 ₽ |
        | Москва | 510 ₽ | Север | Лишнее |

        > Прогноз
        > на декабрь

        1. Первый пункт
           продолжение
           - Подпункт
        - [x] Сделано

        ~~~swift
        print("Привет")
        ~~~

        ---

        Текст под таблицей.
        """
        let blocks = MarkdownBlock.parse(response)
        let expected: [MarkdownBlock] = [
            .heading(1, "Сводка"),
            .table(["Город", "Расходы", "Линия"], [.leading, .trailing, .center], [
                ["Тверь", "**150 ₽**", "`x|y`"],
                ["Санкт|Петербург", "190 ₽", ""],
                ["Москва", "510 ₽", "Север"]
            ]),
            .quote("Прогноз\nна декабрь"),
            .list([
                .init(marker: "1.", text: "Первый пункт\nпродолжение", depth: 0),
                .init(marker: "•", text: "Подпункт", depth: 1),
                .init(marker: "✓", text: "Сделано", depth: 0)
            ]),
            .fence("swift", "print(\"Привет\")"),
            .rule,
            .paragraph("Текст под таблицей.")
        ]
        precondition(blocks == expected, "\(blocks)")
        precondition(MarkdownBlock.parse("| A | B |\n| -- |") == [.paragraph("| A | B |\n| -- |")])
        precondition(MarkdownBlock.parse("```\n| A | B |\n| --- | --- |") == [.fence("", "| A | B |\n| --- | --- |")])
        precondition(MarkdownBlock.parse("| *a* |\n| --- |") == [.table(["*a*"], [.leading], [])])
        precondition(MarkdownBlock.parse("#### Пример ###\n\n> Цитата") == [.heading(4, "Пример"), .quote("Цитата")])
        let narrowHeader = MarkdownTableHeader(values: ["Маршрут вдоль озера", "Время", "Цена"],
                                               alignments: [.leading, .center, .trailing])
        let narrowRows = [["У съезда с главной дороги", "09:25", "1800 ₽"]]
        let compact = narrowHeader.columnWidths(rows: narrowRows, viewport: 264, unit: 7)
        precondition(abs(compact.reduce(0, +) - 264) < 0.01 && compact.allSatisfy { $0 >= 70 })
        let scrolled = narrowHeader.columnWidths(rows: narrowRows, viewport: 180, unit: 7)
        precondition(scrolled.reduce(0, +) > 180)
        precondition(MarkdownBlock.parse("    | A | B |\n    | --- | --- |") == [.paragraph("    | A | B |\n    | --- | --- |")])
        print("Markdown smoke passed")
    }
}
