# Example Order App

A small Python order-processing app used as a fixture repo for review-agent
eval cases. Each case's PR diff (`fixture.files` in `input.yaml`) is layered
on top of this baseline.

`bin/` holds the command-line tools the app shells out to: `pdftemplate`
renders a bundled static template to PDF. Run the app with `bin/` on
`PATH`.
