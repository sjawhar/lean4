module

/-! LINUX-2856: the library's input_file dependency must invalidate derived facets. -/

public section

def inputValue : String := include_str "data.txt"

end

-- Outside the public section, so the proof sees this module's body of `inputValue`.
example : inputValue = "one\n" := rfl
