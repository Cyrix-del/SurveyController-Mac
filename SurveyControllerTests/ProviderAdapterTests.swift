import XCTest
@testable import SurveyController

final class ProviderAdapterTests: XCTestCase {
    func test_tencent_maps_jump_and_display_dependencies() throws {
        let raw: [ProviderJSON] = [
            ["id": "q-first", "type": "radio", "page_id": "p-a", "title": "选择", "options": [
                ["id": "o-1", "text": "显示", "display": ["q-second"]],
                ["id": "o-2", "text": "结束", "goto": "finish"],
            ]],
            ["id": "q-second", "type": "text", "page_id": "p-a", "title": "填写", "refer": ["q-first"]],
        ]
        let questions = try TencentProvider.standardize(raw)
        XCTAssertEqual(questions.map(\.providerQuestionId), ["q-first", "q-second"])
        XCTAssertTrue(questions[0].hasJump)
        XCTAssertEqual(questions[0].logicParseStatus, "complete")
        XCTAssertEqual(questions[1].displayConditions.first?["condition_question_num"] as? Int, 1)
        XCTAssertEqual(questions[1].displayConditions.first?["condition_option_indices"] as? [Int], [0])
    }

    func test_tencent_encodes_checked_options_and_selected_fill() throws {
        let question: ProviderJSON = [
            "id": "q-a", "type": "radio", "options": [
                ["id": "o-a", "text": "A"],
                ["id": "o-b", "text": "B {fillblank-b}"],
            ],
        ]
        let result = try XCTUnwrap(TencentProvider.encode(
            question, action: AnswerAction(selectedIndices: [1], optionFillTexts: [(1, "补充")])
        ).first)
        XCTAssertEqual(result.objects("options").map { $0.text("id") }, ["o-b"])
        XCTAssertEqual(result.objects("options").map { $0.int("checked") }, [1])
        XCTAssertEqual(result.objects("blanks").first?.text("id"), "fillblank-b")
        XCTAssertEqual(result.objects("blanks").first?.text("value"), "补充")
    }

    func test_tencent_uses_the_same_order_for_chained_paths_and_scores() throws {
        let chained: ProviderJSON = [
            "id": "q-chain", "type": "chained_selects", "page_id": "page",
            "levels": ["省", "市"],
            "groups": [["north", "北", [["north-a", "甲"], ["north-b", "乙"]]], ["south", "南"]],
        ]
        let score: ProviderJSON = [
            "id": "q-score", "type": "star", "star_num": 3,
            "star_begin_num": 4, "revert_sort": true,
        ]
        let questions = try TencentProvider.standardize([chained, score])
        XCTAssertEqual(questions[0].optionTexts, ["北 / 甲", "北 / 乙", "南"])
        XCTAssertEqual(questions[0].typeCode, "7")
        XCTAssertFalse(questions[0].unsupported)
        XCTAssertEqual(questions[1].optionTexts, ["6", "5", "4"])

        let path = try XCTUnwrap(TencentProvider.encode(chained, action: AnswerAction(selectedIndices: [1])).first)
        XCTAssertEqual(path["id_list"] as? [String], ["north", "north-b"])
        XCTAssertEqual(path["text_list"] as? [String], ["北", "乙"])
        let rating = try XCTUnwrap(TencentProvider.encode(score, action: AnswerAction(selectedIndices: [1])).first)
        XCTAssertEqual(rating.text("id"), "q-score")
        XCTAssertEqual(rating.text("text"), "5")
        XCTAssertThrowsError(try TencentProvider.encode(chained, action: AnswerAction(selectedIndices: [3])))
        var invalid = chained
        invalid["groups"] = [["duplicate", "甲"], ["duplicate", "乙"]]
        XCTAssertThrowsError(try TencentProvider.standardize([invalid]))
    }

    func test_tencent_matrix_encodes_row_groups_and_rejects_missing_answers() throws {
        let rating: ProviderJSON = [
            "id": "m1", "type": "matrix_star", "star_begin_num": 3, "star_num": 4, "revert_sort": true,
            "sub_titles": [["id": "row", "text": "服务"]],
        ]
        let radio: ProviderJSON = [
            "id": "m2", "type": "matrix_radio", "sub_titles": [["id": "row", "text": "服务"]],
            "options": [["id": "choice", "text": "满意"]],
        ]
        let ratingPayload = try XCTUnwrap(TencentProvider.encode(rating, action: AnswerAction(matrixIndices: [1])).first)
        XCTAssertEqual(ratingPayload.text("id"), "m1")
        XCTAssertEqual(ratingPayload.objects("groups").first?.text("text"), "5")
        let radioPayload = try XCTUnwrap(TencentProvider.encode(radio, action: AnswerAction(matrixIndices: [0])).first)
        let row = try XCTUnwrap(radioPayload.objects("groups").first)
        XCTAssertEqual(row.text("id"), "row")
        XCTAssertEqual(row.objects("options").first?.text("id"), "choice")
        XCTAssertEqual(row.objects("options").first?.int("checked"), 1)
        XCTAssertThrowsError(try TencentProvider.encode(radio, action: AnswerAction(matrixIndices: [0, 0])))
    }

    func test_credamo_handles_worksheet_shape_and_matrix_encoding() throws {
        let item: ProviderJSON = [
            "qstId": 11, "qstNo": "Q3", "questionType": 4, "qstTitle": "矩阵",
            "choices": [["choiceId": 21, "display": "行"]],
            "answers": [["answerId": 31, "display": "列"]],
        ]
        let raw = CredamoProvider.rawQuestions(["blocks": [["elements": [["question": item]]]]])
        let question = try XCTUnwrap(CredamoProvider.standardize(raw).first)
        XCTAssertEqual(question.num, 3)
        XCTAssertEqual(question.optionTexts, ["列"])
        XCTAssertEqual(question.rowTexts, ["行"])

        let answer = try CredamoProvider.encode(item, action: AnswerAction(matrixIndices: [0]))
        let row = try XCTUnwrap(answer.objects("answerQstChoiceList").first)
        XCTAssertEqual(row.int("choiceId"), 21)
        XCTAssertEqual(row.objects("choiceAnswerList").first?.int("answerId"), 31)
    }

    func test_credamo_datetime_window_keeps_end_within_window() {
        let start = CredamoProvider.startTime(window: (1000, 5000), fallback: 10, duration: 2000)
        XCTAssertGreaterThanOrEqual(start, 1000)
        XCTAssertLessThanOrEqual(start + 2000, 5000)
        XCTAssertEqual(CredamoProvider.startTime(window: (0, 0), fallback: 10, duration: 2000), 10)
    }
}
