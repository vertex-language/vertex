//! Source files (exception 1): `package name`, then imports, then items.

use vsc_ast::token::{Delimiter, IdentIsRaw, TokenKind};
use vsc_ast::{Import, ImportItem, PackageDecl, SourceFile, Visibility, VisibilityKind};
use vsc_span::{Ident, kw};

use super::{PResult, Parser};

impl<'a> Parser<'a> {
    pub fn parse_source_file(&mut self) -> SourceFile {
        let lo = self.token.span;
        while self.eat(TokenKind::Semi) {}

        // Attributes and `///` doc comments before `package` belong to the
        // package (Vertex has no `//!`); otherwise they
        // belong to the first item, which `parse_item_list` will parse.
        let checkpoint = (self.pos, self.token, self.prev_token);
        let package = match self.parse_outer_attributes() {
            Ok(attrs) if self.is_package_decl() => match self.parse_package_decl(attrs) {
                Ok(decl) => Some(decl),
                Err(err) => {
                    err.emit();
                    self.recover_stmt();
                    None
                }
            },
            Ok(_) => {
                (self.pos, self.token, self.prev_token) = checkpoint;
                None
            }
            Err(err) => {
                err.cancel();
                (self.pos, self.token, self.prev_token) = checkpoint;
                None
            }
        };

        let mut imports = Vec::new();
        loop {
            while self.eat(TokenKind::Semi) {}
            // Attributes before an import are its own (`@cfg(windows)`); before
            // anything else they belong to the first item.
            let checkpoint = (self.pos, self.token, self.prev_token);
            let attrs = match self.parse_outer_attributes() {
                Ok(attrs) if self.is_import_decl() => attrs,
                Ok(_) => {
                    (self.pos, self.token, self.prev_token) = checkpoint;
                    break;
                }
                Err(err) => {
                    err.cancel();
                    (self.pos, self.token, self.prev_token) = checkpoint;
                    break;
                }
            };
            match self.parse_import_decl().map(|mut spec| {
                spec.attrs = attrs;
                spec
            }) {
                Ok(spec) => {
                    imports.push(spec);
                    if let Err(err) = self.expect_terminator("imports") {
                        err.emit();
                        self.recover_stmt();
                    }
                }
                Err(err) => {
                    err.emit();
                    self.recover_stmt();
                }
            }
        }

        let items = self.parse_item_list(false);
        SourceFile { package, imports, items, span: lo.to(self.prev_token.span) }
    }

    /// `package name`: the name is followed by the end of the line.
    fn is_package_decl(&self) -> bool {
        self.check_keyword(kw::Package)
            && self.look_ahead(1).is_non_keyword_ident()
            && {
                let after = self.look_ahead(2);
                after.line_break_before || matches!(after.kind, TokenKind::Semi | TokenKind::Eof)
            }
    }

    fn parse_package_decl(&mut self, attrs: vsc_ast::AttrVec) -> PResult<'a, PackageDecl> {
        let lo = attrs.first().map(|a| a.span).unwrap_or(self.token.span);
        self.expect_keyword(kw::Package)?;
        let name = self.parse_ident()?;
        let span = lo.to(self.prev_token.span);
        self.expect_terminator("declarations")?;
        Ok(PackageDecl { attrs, name, span })
    }

    /// `import …`, `public import …`, or `internal import …`.
    fn is_import_decl(&self) -> bool {
        self.check_keyword(kw::Import)
            || ((self.check_keyword(kw::Public) || self.check_keyword(kw::Internal))
                && self.look_ahead(1).is_keyword(kw::Import))
    }

    /// `import "path"`, `import name from "path"`, `import { … } from "path"`,
    /// or `import name, { … } from "path"`, optionally prefixed with `public`
    /// or `internal` to re-export the imported bindings.
    pub fn parse_import_decl(&mut self) -> PResult<'a, Import> {
        let lo = self.token.span;
        let vis = if self.eat_keyword(kw::Public) {
            Visibility { kind: VisibilityKind::Public, span: self.prev_token.span }
        } else if self.eat_keyword(kw::Internal) {
            Visibility { kind: VisibilityKind::Internal, span: self.prev_token.span }
        } else {
            Visibility::inherited(lo.shrink_to_lo())
        };
        self.expect_keyword(kw::Import)?;

        if let Some(path) = self.parse_str_lit() {
            if path.symbol.as_str().is_empty() {
                self.dcx().span_err(path.span, "import path is empty");
            }
            return Ok(Import {
                attrs: Default::default(),
                vis,
                rename: None,
                items: None,
                path: path.symbol,
                path_span: path.span,
                span: lo.to(self.prev_token.span),
            });
        }

        let rename = match self.token.ident() {
            Some((ident, IdentIsRaw::Yes)) => {
                self.bump();
                Some(ident)
            }
            Some((ident, IdentIsRaw::No)) if !ident.is_reserved() || ident.name == kw::Underscore => {
                self.bump();
                Some(Ident::new(ident.name, ident.span))
            }
            _ => None,
        };

        let items = if rename.is_some() && self.eat(TokenKind::Comma) {
            Some(self.parse_named_imports()?)
        } else if rename.is_none() && self.check(TokenKind::OpenBrace) {
            Some(self.parse_named_imports()?)
        } else {
            None
        };

        if rename.is_none() && items.is_none() {
            let mut err = self.expected_found("an import path string");
            if self.check_path_segment_ident() || self.check(TokenKind::Dot) {
                err.help("import paths are strings: `import \"fs\"`");
            }
            return Err(err);
        }

        self.expect_keyword(kw::From)?;
        let Some(path) = self.parse_str_lit() else {
            let mut err = self.expected_found("an import path string");
            if self.check_path_segment_ident() || self.check(TokenKind::Dot) {
                err.help("import paths are strings: `import \"fs\"`");
            }
            return Err(err);
        };
        if path.symbol.as_str().is_empty() {
            self.dcx().span_err(path.span, "import path is empty");
        }
        Ok(Import {
            attrs: Default::default(),
            vis,
            rename,
            items,
            path: path.symbol,
            path_span: path.span,
            span: lo.to(self.prev_token.span),
        })
    }

    fn parse_named_imports(&mut self) -> PResult<'a, Vec<ImportItem>> {
        let (items, _) = self.parse_delim_comma_seq(Delimiter::Brace, |this| {
            let lo = this.token.span;
            let ident = this.parse_ident()?;
            let rename = if this.eat_keyword(kw::As) {
                Some(this.parse_ident_or_underscore()?)
            } else {
                None
            };
            Ok(ImportItem { ident, rename, span: lo.to(this.prev_token.span) })
        })?;
        Ok(items)
    }
}
