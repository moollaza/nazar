import sys
def edit(p,f):
    s=open(p).read(); t=f(s); assert t!=s,p; open(p,'w').write(t)
def rep(a,b):
    def f(s):
        assert s.count(a)==1,(a,s.count(a)); return s.replace(a,b)
    return f
edit('StatusMonitorTests/IgnoreIncidentTests.swift',lambda s:s.replace('import XCTest','import SwiftUI\nimport XCTest',1)+'\n'+open('shots/render.txt').read())
edit('StatusMonitorUITests/StatusMonitorUITests.swift',lambda s:s[:s.rindex('}\n')]+open('shots/ui.txt').read())
edit('StatusMonitorApp.swift',rep('''        let uiTestMode = args.contains("-UITestMode")
''','''        let uiTestMode = args.contains("-UITestMode")
        if args.contains("-UITestDark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
'''))
V='Views/ServiceDetailView.swift'
edit(V,rep('isOpen: $showsIgnored)\n','isOpen: $showsIgnored)\n                .onAppear { if ShotHooks.open { DispatchQueue.main.async { showsIgnored = true } } }\n'))
edit(V,rep('                // Outside the button, so its focus ring','                .onAppear { if ShotHooks.row == incident.id { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { toggleExpanded() } } }\n                // Outside the button, so its focus ring'))
edit(V,lambda s:s+'\nenum ShotHooks { static var open = false; static var row: String? }\n')
