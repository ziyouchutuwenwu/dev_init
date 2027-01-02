defmodule Web.Rules.ConditionEvaluatorTest do
  use ExUnit.Case, async: true

  alias Web.Rules.ConditionEvaluator

  test "evaluates nested all/any condition: person AND (absent helmet OR absent vest)" do
    condition = %{
      "op" => "all",
      "items" => [
        %{"type" => "class_present", "label" => "person", "min_count" => 1, "min_conf" => 0.6},
        %{
          "op" => "any",
          "items" => [
            %{"type" => "class_absent", "label" => "helmet"},
            %{"type" => "class_absent", "label" => "safety_vest"}
          ]
        }
      ]
    }

    # Person without helmet -> true
    assert ConditionEvaluator.evaluate(condition, [
             %{"label" => "person", "confidence" => 0.9},
             %{"label" => "safety-vest", "confidence" => 0.8}
           ])

    # Person wearing both hardhat (alias for helmet) and safety_vest -> false
    refute ConditionEvaluator.evaluate(condition, [
             %{"label" => "person", "confidence" => 0.9},
             %{"label" => "hardhat", "confidence" => 0.85},
             %{"label" => "safety_vest", "confidence" => 0.8}
           ])

    # Person below min_conf -> false
    refute ConditionEvaluator.evaluate(condition, [
             %{"label" => "person", "confidence" => 0.4}
           ])
  end

  test "evaluates text_match equals, contains, and regex" do
    detections = [%{"label" => "license_plate", "text" => "粤B12345", "confidence" => 0.95}]

    assert ConditionEvaluator.evaluate(
             %{"type" => "text_match", "operator" => "equals", "value" => "粤B12345"},
             detections
           )

    assert ConditionEvaluator.evaluate(
             %{"type" => "text_match", "operator" => "contains", "value" => "粤B"},
             detections
           )

    assert ConditionEvaluator.evaluate(
             %{"type" => "text_match", "operator" => "regex", "value" => "^粤[A-Z]\\d{5}$"},
             detections
           )

    refute ConditionEvaluator.evaluate(
             %{"type" => "text_match", "operator" => "equals", "value" => "京A00001"},
             detections
           )
  end

  test "evaluates not combinator and rejects removed seq/rule_hit" do
    detections = [%{"label" => "person", "confidence" => 0.9}]

    assert ConditionEvaluator.evaluate(
             %{"op" => "not", "item" => %{"type" => "class_present", "label" => "hardhat"}},
             detections
           )

    refute ConditionEvaluator.evaluate(
             %{"op" => "not", "item" => %{"type" => "class_present", "label" => "person"}},
             detections
           )

    refute ConditionEvaluator.evaluate(
             %{"type" => "rule_hit", "rule_id" => "rule_hardhat"},
             detections
           )

    refute ConditionEvaluator.evaluate(
             %{"op" => "seq", "items" => [%{"type" => "class_present", "label" => "person"}]},
             detections
           )
  end

  test "supports min_count and max_count on class_present" do
    detections = [
      %{"label" => "person", "confidence" => 0.8},
      %{"label" => "person", "confidence" => 0.9}
    ]

    assert ConditionEvaluator.evaluate(
             %{"type" => "class_present", "label" => "person", "min_count" => 2, "max_count" => 3},
             detections
           )

    refute ConditionEvaluator.evaluate(
             %{"type" => "class_present", "label" => "person", "min_count" => 3},
             detections
           )
  end
end
