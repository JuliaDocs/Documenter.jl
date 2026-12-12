"""
$(SIGNATURES)

Traverses a [`Documenter.Document`](@ref) and process internal links and
references.

- Links containing `@ref` URLs are replaced with their real URLs. This
  delegates to [`xref`](@ref), which in turn delegates to the
  [`XRefResolvers.XRefResolverPipeline`](@ref).
- Links to local (`.md`) documents are rewritten to link to the corresponding
  path in the output build.
- For links to local files or images, check that the linked files exist.
"""
function crossref(doc::Documenter.Document)
    for (src, page) in doc.blueprint.pages
        # Seed with the global defaults, just like the expander does; page-local
        # `@meta` blocks are re-applied on top while walking the AST below.
        copy!(page.globals.meta, doc.user.meta)
        crossref(doc, page, page.mdast)
    end
    return
end

function crossref(doc::Documenter.Document, page, mdast::MarkdownAST.Node; origin = nothing)
    meta = page.globals.meta
    for node in AbstractTrees.PreOrderDFS(mdast)
        if node.element isa Documenter.MetaNode
            merge!(meta, node.element.dict)
        elseif node.element isa Documenter.DocsNode
            # the docstring AST trees are not part of the tree of the page, so we need to explicitly
            # call crossref() on them to update the links there. We also need up update
            # the CurrentModule meta key as needed, to make sure we find the correct
            # relative refs within docstrings
            tmp = get(page.globals.meta, :CurrentModule, nothing)
            docsnode = node.element
            for (docstr, docmeta, result) in zip(
                    docsnode.mdasts, docsnode.metas, docsnode.results
                )
                mod = get(docmeta, :module, nothing)
                isnothing(mod) || (meta[:CurrentModule] = mod)
                crossref(doc, page, docstr; origin = (docsnode.object, result))
            end
            if isnothing(tmp)
                delete!(meta, :CurrentModule)
            else
                meta[:CurrentModule] = tmp
            end
        elseif node.element isa MarkdownAST.Link
            link_url = node.element.destination
            if Documenter.isabsurl(link_url) || startswith(link_url, "mailto:")
                # Absolute / external links simply get left alone
            else
                if occursin(XREF_REGEX, link_url)
                    xref(node, meta, page, doc; origin = origin)
                else
                    local_links!(node, meta, page, doc)
                end
            end
        elseif node.element isa MarkdownAST.Image
            # Images must be either be …
            if Documenter.isabsurl(node.element.destination)
                # … absolute / external links (no further processing) …
            else
                # … or local links (no at-ref syntax for those at the moment)
                local_links!(node, meta, page, doc)
            end
        end
    end
    return
end

function local_links!(node::MarkdownAST.Node, meta, page, doc)
    @assert node.element isa Union{MarkdownAST.Link, MarkdownAST.Image}
    link_url = node.element.destination
    @assert !Documenter.isabsurl(link_url)
    @assert !startswith(link_url, "mailto:")

    # For any local link, we check that it is actually pointing to a file.
    path, fragment = splitfragment(link_url)
    # Links starting with a # are references within the same file -- so there's not much
    # for us to do here, except to just construct the PageLink object. Note that we do
    # not verify that the fragments are valid -- there might be reasons why people want to
    # use custom fragments, in particular in the HTML output.
    if isempty(path)
        if node.element isa MarkdownAST.Image
            @docerror(
                doc, :cross_references,
                "invalid local image: path missing in $(Documenter.locrepr(doc, page))",
                link = node
            )
            return
        end
        node.element = Documenter.PageLink(page, fragment)
        return
    elseif Sys.iswindows() && ':' in path
        @docerror(
            doc, :cross_references,
            "invalid local link/image: colons not allowed in paths on Windows in $(Documenter.locrepr(doc, page))",
            link = node
        )
        return
    end
    # This path should be relative to doc.user.build, which is kinda line doc.user.source,
    # since most non-md files get copied to doc.user.build.
    path = normpath(joinpath(dirname(Documenter.pagekey(doc, page)), path))
    if startswith(path, "..")
        @docerror(
            doc, :cross_references,
            "invalid local link/image: path pointing to a file outside of build directory in $(Documenter.locrepr(doc, page))",
            link = node
        )
        return
    elseif path in keys(doc.blueprint.pages)
        node.element = Documenter.PageLink(doc.blueprint.pages[path], fragment)
        return
    elseif isfile(joinpath(doc.user.root, doc.user.build, path))
        if endswith(path, ".md")
            @warn "referring to a MD file that is not included in documentation build" path node
        end
        if node.element isa MarkdownAST.Image
            if !isempty(fragment)
                @docerror(
                    doc, :cross_references,
                    "invalid local image: path contains a fragment in $(Documenter.locrepr(doc, page))",
                    link = node
                )
            end
            node.element = Documenter.LocalImage(path)
        else
            node.element = Documenter.LocalLink(path, fragment)
        end
        return
    else
        @docerror(
            doc, :cross_references,
            "invalid local link/image: file does not exist in $(Documenter.locrepr(doc, page))",
            link = node
        )
        return
    end
end

function splitfragment(s)
    xs = split(s, '#', limit = 2)
    return xs[1], get(xs, 2, "")
end

# Dispatch pipeline for @ref links
# --------------------------------

module XRefResolvers
    import ..Documenter  # import for docstrings only
    import ..Documenter.Remotes #  import for docstrings only
    import ..Documenter.Selectors

    """The default pipeline for resolving `@ref` links.

    The steps for trying to resolve links are:

    - [`XRefResolvers.Docs`](@ref) for links like ```[`Documenter.makedocs`](@ref)```
    - [`XRefResolvers.Issue`](@ref) for links like `[#11](@ref)`
    - [`XRefResolvers.Header`](@ref) for links like `[Section Header](@ref)`

    A step only matches the link syntax it serves. Plain text is a header reference and
    nothing else; backticked text is a docstring reference first and a header second, since
    a header title may itself be code.

    Each step may or may not be able to resolve the link. Processing continues until the
    link is resolved or the end of the pipeline is reached. A step that cannot resolve a
    link says why in `errors` and leaves the link alone; no step ends the pipeline early,
    since plugins append steps to it and a step that stops decides for steps it cannot see
    ([#2843](https://github.com/JuliaDocs/Documenter.jl/issues/2843)). If the link is still
    unresolved after the last step, [`Documenter.xref`](@ref) issues an error that includes
    any accumulated error messages. Failure to resolve an `@ref` link will fail
    [`Documenter.makedocs`](@ref) if it is not called with `warnonly=true`.

    The default pipeline could be extended by plugins using the general [`Selectors`](@ref)
    machinery.

    Each pipeline step receives the following arguments:

    * `node`: the `MarkdownAST.Node` representing the link. To resolve the `@ref` URL, any
      pipeline step can modify the node.
    * `slug`: the "slug" for the link, see [`Documenter.xref`](@ref)
    * `meta`: a dictionary of metadata, see [`@meta` block](@ref)
    * `page`: the [`Documenter.Page`](@ref) object containing the `node`
    * `doc`: the [`Documenter.Document`](@ref) instance representing the full site
    * `errors`: a list of strings of error messages accumulated in the
      `XRefResolverPipeline`. If a pipeline step indicates that it might be able to resolve
      a `@ref` link ([`Selectors.matcher`](@ref) is `true`), but then encounters an error in
      [`Selectors.runner`](@ref) that prevents resolution, it should push an error message
      to the list of `errors` to explain the failure. These accumulated errors will be shown
      if (and only if) the entire pipeline fails to resolve the link.

    The [`Selectors.matcher`](@ref) of any custom pipeline step should use
    [`Documenter.xref_unresolved`](@ref) to check whether the link was already resolved in an
    earlier pipeline step.
    """
    abstract type XRefResolverPipeline <: Selectors.AbstractSelector end

    Selectors.strict(::Type{T}) where {T <: XRefResolverPipeline} = false

    """Resolve `@ref` links for headers.

    This runs if the `slug` corresponds to a known local section title, and resolves the
    `node` to link to that section.

    It also makes a second attempt at backticked link text. That syntax ordinarily
    references a docstring, which is why [`XRefResolvers.Docs`](@ref) gets it first, but a
    header title may itself be code, as in ``` ### `JULIA_EDITOR` ```.
    """
    abstract type Header <: XRefResolverPipeline end

    """Resolve `@ref` links for issues.

    This runs if the `slug` is `"#"` followed by one or more digits and tries to link to an
    issue number using [`Remotes.issueurl`](@ref).
    """
    abstract type Issue <: XRefResolverPipeline end

    """Resolve `@ref` links for docstrings.

    This runs first, since backticked link text is a docstring reference, and tries to find
    a code binding for the given `slug`, linking to its docstring.
    """
    abstract type Docs <: XRefResolverPipeline end

end

Selectors.order(::Type{XRefResolvers.Docs}) = 1.0
Selectors.order(::Type{XRefResolvers.Issue}) = 2.0
Selectors.order(::Type{XRefResolvers.Header}) = 3.0


"""
$(SIGNATURES)

Checks whether `node` is a link with an `@ref` URL. Any step in the
[`XRefResolvers.XRefResolverPipeline`](@ref) should use this to determine whether the `node`
still needs to be resolved.
"""
function xref_unresolved(node)
    return (node.element isa MarkdownAST.Link) &&
        occursin(XREF_REGEX, node.element.destination)
end


function Selectors.matcher(::Type{XRefResolvers.Header}, node, slug, meta, page, doc, errors)
    xref_unresolved(node) || return false
    info = classifyxref(node, doc.internal.anchors)
    info.kind ∈ (:implicit_header, :explicit_header_title, :explicit_header_id) && return true
    # Backticked text naming a header, which XRefResolvers.Docs has already declined.
    return info.kind === :implicit_docs && anchor_exists(doc.internal.anchors, info.slug)
end

function Selectors.runner(::Type{XRefResolvers.Header}, node, slug, meta, page, doc, errors)
    info = classifyxref(node, doc.internal.anchors)
    return namedxref(node, info.slug, meta, page, doc, errors)
end


function Selectors.matcher(::Type{XRefResolvers.Issue}, node, slug, meta, page, doc, errors)
    xref_unresolved(node) || return false
    return classifyxref(node, doc.internal.anchors).kind == :issue
end

function Selectors.runner(::Type{XRefResolvers.Issue}, node, slug, meta, page, doc, errors)
    info = classifyxref(node, doc.internal.anchors)
    return issue_xref(node, info.target, meta, page, doc, errors)
end


function Selectors.matcher(::Type{XRefResolvers.Docs}, node, slug, meta, page, doc, errors)
    xref_unresolved(node) || return false
    return classifyxref(node, doc.internal.anchors).kind ∈ (:implicit_docs, :explicit_docs)
end

function Selectors.runner(::Type{XRefResolvers.Docs}, node, slug, meta, page, doc, errors)
    info = classifyxref(node, doc.internal.anchors)
    return docsxref(node, info.target, meta, page, doc, errors)
end


# Finalizer (not used) …
Selectors.runner(::Type{XRefResolvers.XRefResolverPipeline}, args...) = nothing
# – in principle, this finalizer could do the final `@docerror`, but it's just a little more
# robust to do it in `xref` after the `dispatch`. That way, it doesn't break if some plugin
# does something unexpected with `Selectors.strict`.


"""
$(SIGNATURES)

Resolve a `MarkdownAST.Link` node with an `@ref` URL.

This delegates to [`XRefResolvers.XRefResolverPipeline`](@ref). In addition to forwarding
the `node`, `meta`, `page`, and `doc` arguments, it also passes a `slug` to the pipeline
that any pipeline step can use to easily resolve the link target. This `slug` is obtained as
follows:

- For, e.g, ```[`Documenter.makedocs`](@ref)``` or ```[text](@ref `Documenter.makedocs`)```, the
  `slug` is `"Documenter.makedocs"`
- For, e.g, ```[Hosting Documentation](@ref)``` or `[text](@ref "Hosting Documentation")`,
  the `slug` is the sluggified version of the given section title, `"Hosting-Documentation"` in
  this case.
"""
function xref(node::MarkdownAST.Node, meta, page, doc; origin = nothing)
    @assert node.element isa MarkdownAST.Link
    info = classifyxref(node, doc.internal.anchors)
    errors = String[]
    Selectors.dispatch(
        XRefResolvers.XRefResolverPipeline, node, info.slug, meta, page, doc, errors
    )
    # finalizer
    if xref_unresolved(node)
        md_str = strip(Markdown.plain(_link_node_as_md(node)))
        location = xref_location(doc, page, origin)
        msg = "Cannot resolve @ref for md$(repr(md_str)) in $location."
        if (length(errors) > 0)
            msg *= ("\n" * join([string("- ", err) for err in errors], "\n"))
        end
        @docerror(doc, :cross_references, msg)
    end
    return nothing
end

function xref_location(doc, page, origin)
    location = Documenter.locrepr(doc, page)
    isnothing(origin) && return location

    object, result = origin
    source = "docstring for `$object`"
    path = get(result.data, :path, nothing)
    if path isa AbstractString && !isempty(path) && path != "none"
        source *= " at $(Documenter.locrepr(String(path)))"
        line = get(result.data, :linenumber, nothing)
        if line isa Integer && line > 0
            source *= ":$line"
        end
    end
    return "$location ($source)"
end


# Helper to convert MarkdownAST link node to a Markdown.MD object
function _link_node_as_md(node::MarkdownAST.Node)
    @assert node.element isa MarkdownAST.Link
    document = MarkdownAST.@ast MarkdownAST.Document() do
        MarkdownAST.Paragraph() do
            MarkdownAST.copy_tree(node)
        end
    end
    return convert(Markdown.MD, document)
end


"""
Parse the `link.url` field of an `@ref` link. Returns `nothing` if it's not an `@ref`,
an empty string if the reference link has no label, or a whitespace-stripped version of the
label.
"""
function xrefname(link_url::AbstractString)
    m = match(XREF_REGEX, link_url)
    isnothing(m) && return nothing
    return isnothing(m[1]) ? "" : strip(m[1])
end

function linkcontent(node::MarkdownAST.Node)
    isa(node.element, MarkdownAST.Link) || return nothing

    if length(node.children) == 1
        child = first(node.children).element
        if isa(child, MarkdownAST.Code)
            return (:code, child.code)
        elseif isa(child, MarkdownAST.Text)
            return (:text, child.text)
        end
    end

    text = MDFlatten.mdflatten(node)
    return (:complex, text)
end

function classifyxref(node::MarkdownAST.Node, anchors::AnchorMap)
    @assert node.element isa MarkdownAST.Link
    dest = xrefname(node.element.destination)
    @assert !isnothing(dest)
    return classifyxref(dest, linkcontent(node), anchors)
end

function classifyxref(dest::AbstractString, content::Tuple{Symbol, <:AbstractString}, anchors::AnchorMap)
    content_kind, content_text = content
    if isempty(dest)
        if occursin(ISSUE_REGEX, content_text)
            return (kind = :issue, target = lstrip(content_text, '#'), slug = content_text)
        elseif content_kind == :code
            return (kind = :implicit_docs, target = content_text, slug = content_text)
        else
            return (
                kind = :implicit_header,
                target = content_text,
                slug = Documenter.slugify(content_text),
            )
        end
    elseif occursin(QUOTED_XREF_REGEX, dest)
        title = strip_wrapping(dest)
        return (
            kind = :explicit_header_title,
            target = title,
            slug = Documenter.slugify(title),
        )
    elseif occursin(ISSUE_REGEX, dest)
        return (kind = :issue, target = lstrip(dest, '#'), slug = dest)
    elseif occursin(BACKTICK_XREF_REGEX, dest)
        code = strip_wrapping(dest)
        return (kind = :explicit_docs, target = code, slug = code)
    elseif anchor_exists(anchors, dest) || occursin(DASHED_XREF_ID_REGEX, dest)
        return (kind = :explicit_header_id, target = dest, slug = dest)
    else
        return (kind = :explicit_docs, target = dest, slug = dest)
    end
end

strip_wrapping(s::AbstractString) = s[2:prevind(s, lastindex(s))]

"""Regular expression for an `@ref` link url.

This is used by the [`XRefResolvers.XRefResolverPipeline`](@ref), respectively
[`xref_unresolved`](@ref): as long as the url of the link node still matches `XREF_REGEX`,
the reference remains unresolved and needs further processing in subsequent steps of the
pipeline.
"""
const XREF_REGEX = r"^\s*@ref(\s.*)?$"
const QUOTED_XREF_REGEX = r"^\".+\"$"
const BACKTICK_XREF_REGEX = r"^`.+`$"
const ISSUE_REGEX = r"^#[0-9]+$"
const DASHED_XREF_ID_REGEX = r"^[^-]+(?:-[^-]+)+$"


# Cross referencing headers.
# --------------------------

function namedxref(node::MarkdownAST.Node, slug, meta, page, doc, errors)
    @assert node.element isa MarkdownAST.Link
    anchors = doc.internal.anchors
    if !anchor_exists(anchors, slug)
        push!(errors, "Header or `@id` anchor with slug '$slug' in $(Documenter.locrepr(doc, page)) does not exist.")
    end
    # Add the link to list of local uncheck links.
    doc.internal.locallinks[node.element] = node.element.destination
    # Error checking: `slug` should exist and be unique.
    # TODO: handle non-unique slugs.
    if anchor_isunique(anchors, slug)
        # Replace the `@ref` url with a path to the referenced header.
        anchor = Documenter.anchor(anchors, slug)
        pagekey = relpath(anchor.file, doc.user.build)
        page = doc.blueprint.pages[pagekey]
        node.element = Documenter.PageLink(page, anchor_label(anchor))
    else
        push!(errors, "Header or `@id` anchor with slug '$slug' is not unique in $(Documenter.locrepr(doc, page)).")
    end
    return
end

# Cross referencing docstrings.
# -----------------------------

function docsxref(node::MarkdownAST.Node, code, meta, page, doc, errors)
    @assert node.element isa MarkdownAST.Link
    # Add the link to list of local uncheck links.
    doc.internal.locallinks[node.element] = node.element.destination
    if haskey(meta, :CurrentModule)
        # CurrentModule can be set manually for `.md` pages. For a @ref that's
        # inside a docstring, CurrentModule is automatically set to the module
        # containing that docstring.
        modules = [meta[:CurrentModule], Main]
    else
        modules = [Main]
    end
    for (attempt, mod) in enumerate(modules)
        docref = find_docref(code, mod, page, doc)
        if haskey(docref, :error)
            # We'll bail if the parsing of the docref wasn't successful
            msg = "Exception trying to find docref for `$code`: $(docref.error)"
            @debug msg exception = docref.exception  # shows the full backtrace
            push!(errors, msg)
        else
            binding, typesig = docref
            # Try to find a valid object that we can cross-reference.
            object = find_object(doc, binding, typesig)
            if object !== nothing
                if (attempt == 1) || startswith(code, string(binding.mod))
                    # Replace the `@ref` url with a path to the referenced docs.
                    docsnode = doc.internal.objects[object]
                    slug = Documenter.slugify(object)
                    pagekey = relpath(docsnode.page.build, doc.user.build)
                    page = doc.blueprint.pages[pagekey]
                    node.element = Documenter.PageLink(page, slug)
                    break  # stop after first mod with binding we can link to
                else
                    # In the "fallback" attempt 2 in Main we abort if `code` is
                    # not a fully qualified name (it must start with
                    # `binding.mod`)
                    @assert mod == Main
                    msg = "Fallback resolution in $mod for `$code` -> `$(binding.mod).$(binding.var)` is only allowed for fully qualified names"
                    push!(errors, msg)
                end
            else
                msg = "No docstring found in doc for binding `$(binding.mod).$(binding.var)`."
                push!(errors, msg)
            end
        end
    end
    return
end

function find_docref(code, mod, page, doc)
    # Parse the link text and find current module.
    keyword = Symbol(strip(code))
    local ex
    if haskey(Docs.keywords, keyword)
        ex = QuoteNode(keyword)
    else
        try
            ex = Meta.parse(code)
        catch err
            isa(err, Meta.ParseError) || rethrow(err)
            return (error = "unable to parse the reference `$code` in $(Documenter.locrepr(doc, page)).", exception = nothing)
        end
    end

    # Find binding and type signature associated with the link.
    local binding
    try
        binding = Documenter.DocSystem.binding(mod, ex)
    catch err
        return (
            error = "unable to get the binding for `$code` in module $(mod)",
            exception = (err, catch_backtrace()),
        )
        return
    end

    local typesig
    try
        typesig = Core.eval(mod, Documenter.DocSystem.signature(ex, rstrip(code)))
    catch err
        return (
            error = "unable to evaluate the type signature for `$code` in $(Documenter.locrepr(doc, page)) in module $(mod)",
            exception = (err, catch_backtrace()),
        )
    end

    return (binding = binding, typesig = typesig)
end

"""
$(SIGNATURES)

Find the included `Object` in the `doc` matching `binding` and `typesig`. The matching
heuristic isn't too picky about what matches and will only fail when no `Binding`s matching
`binding` have been included.
"""
function find_object(doc::Documenter.Document, binding, typesig)
    object = Documenter.Object(binding, typesig)
    if haskey(doc.internal.objects, object)
        # Exact object matching the requested one.
        return object
    else
        objects = get(doc.internal.bindings, binding, Documenter.Object[])
        if isempty(objects)
            # No bindings match the requested object == FAILED.
            return nothing
        elseif length(objects) == 1
            # Only one possible choice. Use it even if the signature doesn't match.
            return objects[1]
        else
            candidate = find_object(binding, typesig)
            if candidate in objects
                # We've found an actual match out of the possible choices! Use it.
                return candidate
            else
                # Special case: UnionAll signature might be equivalent to an existing object, but not identical
                # See <https://github.com/JuliaDocs/Documenter.jl/issues/2836>
                if isa(typesig, UnionAll)
                    for object in objects
                        if object.binding === candidate.binding &&
                                object.signature == candidate.signature && # equality, not identity!
                                object.noncanonical_extra === candidate.noncanonical_extra
                            return object
                        end
                    end
                end
                # No match in the possible choices. Use the one that was first included.
                return objects[1]
            end
        end
    end
end
function find_object(binding, typesig)
    if Documenter.DocSystem.defined(binding)
        local λ = Documenter.DocSystem.resolve(binding)
        return find_object(λ, binding, typesig)
    else
        return Documenter.Object(binding, typesig)
    end
end
function find_object(λ::Union{Function, DataType}, binding, typesig::DataType)
    if hasmethod(λ, typesig)
        signature = getsig(λ, typesig)
        return Documenter.Object(binding, signature)
    else
        return Documenter.Object(binding, typesig)
    end
end
find_object(::Union{Function, DataType}, binding, ::Union{Union, Type{Union{}}}) = Documenter.Object(binding, Union{})
find_object(other, binding, typesig) = Documenter.Object(binding, typesig)

getsig(λ::Union{Function, DataType}, typesig) = Base.tuple_type_tail(which(λ, typesig).sig)


# Issues/PRs cross referencing.
# -----------------------------

function issue_xref(node::MarkdownAST.Node, num, meta, page, doc, errors)
    @assert node.element isa MarkdownAST.Link
    # Update issue links starting with a hash, but only if our Remote supports it
    issue_url = isnothing(doc.user.remote) ? nothing : Remotes.issueurl(doc.user.remote, num)
    if isnothing(issue_url)
        push!(errors, "unable to generate issue reference for '[`#$num`](@ref)' in $(Documenter.locrepr(doc, page)).")
    else
        node.element.destination = issue_url
    end
    return
end
