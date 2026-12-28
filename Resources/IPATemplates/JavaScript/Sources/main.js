// JavaScriptCore app. See LANGUAGES.md for the native Demo bridge and require().
Demo.setTitle("عداد Demo");
var count = 0;
var countLabel = Demo.label(greetingText());
var input = Demo.textField("اكتب اسمك");
Demo.button("زيادة العداد", function () {
    count += 1;
    Demo.setLabel(countLabel, "العدد: " + count);
});
Demo.button("تحية", function () {
    var name = Demo.getText(input) || "صديق Demo";
    Demo.alert("مرحباً " + name + "!");
});
