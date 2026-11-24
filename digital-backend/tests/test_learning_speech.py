from app.learning_speech import spoken_learning_text


def test_spoken_teaching_skips_math_but_retains_surrounding_explanation():
    text = '用公式 $a+b=c$ 计算。然后使用 =SUMIF(A1:A9,"餐饮",B1:B9) 求和。'

    assert spoken_learning_text(text) == (
        "用公式 请按屏幕上的公式计算 计算。然后使用 请按屏幕上的公式计算 求和。"
    )


def test_spoken_teaching_handles_display_math_and_leaves_plain_text_untouched():
    text = "先看公式：\\[x^2+y^2=z^2\\]。保留 `SUMIF` 名称和 $20 的价格。"

    assert spoken_learning_text(text) == (
        "先看公式：请按屏幕上的公式计算。保留 `SUMIF` 名称和 $20 的价格。"
    )
