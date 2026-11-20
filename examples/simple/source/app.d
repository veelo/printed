import std.stdio;
import std.file;
import std.math;

import printed.canvas;

void main(string[] args)
{
    auto pdfDoc = new PDFDocument();
    auto svgDoc = new SVGDocument();
    auto htmlDoc = new HTMLDocument();

    foreach(renderer; [cast(IRenderingContext2D) pdfDoc, 
                       cast(IRenderingContext2D) svgDoc,
                       cast(IRenderingContext2D) htmlDoc,])
    {
        with(renderer)
        {
            // Fill page with light grey
            fillStyle = brush("#eee");
            fillRect(0, 0, pageWidth, pageHeight);

            // Draw a red line
            strokeStyle = brush("#ff0000");
            lineWidth(4);
            beginPath(100, 150);
            lineTo(100, 250);
            stroke();

            // Draw a blue rect
            lineWidth(2);
            setLineDash([ 2, 1, 1]); // with dash pattern
            strokeStyle = "lightblue";
            strokeRect(50, 50, 40, 40);
            setLineDash(); // without dash pattern
            strokeRect(70, 70, 40, 40);

            // Draw a 50% transparent green triangle
            fillStyle = "rgba(0, 255, 0, 0.5)";
            beginPath(80, 170);
            lineTo(180, 170);
            lineTo(105, 240);
            closePath();
            fill();

            // Hash pattern, inherited colour (stencil), winding fill.
            beginTile(10, 10);
            lineWidth(.5);
            beginPath(-5, 0);
            lineTo(10, 15);
            stroke();
            beginPath(0, -5);
            lineTo(15, 10);
            stroke();
            endTile();

            save();
            translate(100, 30);
            lineWidth(1);
            beginPath(0.0, 0.0);
            lineTo(30.0, 0.0);
            lineTo(30.0, 60.0);
            lineTo(60.0, 60.0);
            lineTo(60.0, 30.0);
            lineTo(0.0, 30.0);
            closePath();
            fillAndStrokeWinding();
            restore();

            // Two-colour checker pattern.
            beginTile(6, 6);
            fillStyle = "purple";
            fillRect(0, 0, 3, 3);
            fillStyle = "darkslateblue";
            fillRect(3, 3, 6, 6);
            endTile();

            strokeStyle = brush("darkblue");
            beginPath(170, 140);
            lineTo(170, 240);
            lineTo(120, 150);
            closePath();
            fillAndStroke();

            // Prepare text settings
            fillStyle = brush("black");
            fontFace("Arial");
            fontWeight(FontWeight.bold);
            fontStyle(FontStyle.italic);
            fontSize(14);

            // Unicode test
            translate(20, 20);
            fillText("çéù%ù»", 0, 0);
            
            // Go to the next page
            newPage();

            // Draw rotated text
            fontStyle(FontStyle.normal);
            save();
                translate(20, 20);
                fillText("Straight", 15, 0);
                rotate(PI / 4);
                fillText("Rotated 45°", 15, 0);

                rotate(PI / 4);
                fillText("Rotated 90°", 15, 0);
            restore();
        }
    }

    /// Draw the result of each specific renderer.
    std.file.write("output.pdf", pdfDoc.bytes);
    std.file.write("output.svg", svgDoc.bytes);
    std.file.write("output.html", htmlDoc.bytes);
}
