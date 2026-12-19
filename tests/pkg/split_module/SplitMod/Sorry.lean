module

/-- A declaration whose private file proves it with `sorry`. -/
public theorem sorryThm : 1 = 1

public theorem usesSorryThm : 1 = 1 := sorryThm
