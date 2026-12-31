using Pkg
Pkg.activate(joinpath(@__DIR__))
using Documenter
using Documenter.LaTeXWriter: strip_latex_math_delimiters

# Debug tabular case
input = "\$\$ \\begin{tabular}{c} a \\end{tabular} \$\$"
println("Input: ", repr(input))

inner = strip_latex_math_delimiters(input)
println("After strip: ", repr(inner))

regex = r"\\begin\{tabular\*?\}"
println("Regex: ", regex)
println("Match: ", startswith(inner, regex))

# Debug left/right case
input2 = "\$\$ \\left[ x \\right] \$\$"
println("\nInput2: ", repr(input2))
inner2 = strip_latex_math_delimiters(input2)
println("After strip2: ", repr(inner2))
println("Match tabular: ", startswith(inner2, regex))