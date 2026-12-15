"""Generates the SSIS project items of WWI_BI_ETL from the SQL walkthrough:
connection managers, Project.params, the 4 stage packages (one Sequence Container per
source table: Begin extract -> Data Flow -> End extract, column metadata taken from the
stage DDL) and the master / model packages. Usage:  python tools/gen_ssis.py
The project file (WWI_BI_ETL.dtproj) is maintained by Visual Studio, not by this script."""
import re, uuid, html, sys, os
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
SQL=str(ROOT/'sql'/'walkthrough')
OUT=str(ROOT/'ssis'/'WWI_BI_ETL'); os.makedirs(OUT, exist_ok=True)
def gid(seed): return '{'+str(uuid.uuid5(uuid.NAMESPACE_URL,'wwi_bi_etl/'+seed)).upper()+'}'
X=lambda s: html.escape(s, quote=True)
CM={'src':('cm_WWI_Source',gid('cm_src')),'bi':('cm_WWI_BI',gid('cm_bi'))}

# ---------- metadata ----------
ddl=open(f'{SQL}/02_stage_ddl.sql').read()
cols={}
for m in re.finditer(r'CREATE TABLE stage\.(\w+) \((.*?)\n\);', ddl, re.S):
    cl=[]
    for line in m.group(2).strip().splitlines():
        mm=re.match(r'\s*(\w+)\s+(\w+)(?:\((\d+)(?:,\s*(\d+))?\))?\s+NULL',line)
        if mm: cl.append((mm.group(1),mm.group(2),mm.group(3),mm.group(4)))
    cols[m.group(1)]=cl
ext=open(f'{SQL}/11_extract.sql').read()
tables=[]
for m in re.finditer(r'-- (\w+\.\w+) -> stage\.(\w+)\s+\[(\w+)\]\n(.*?);\n', ext, re.S):
    tables.append(dict(src=m.group(1),stage=m.group(2),kind=m.group(3),sql=m.group(4).strip()))
assert len(tables)==33, len(tables)

def ssis_type(t,a,b):
    if t=='int': return dict(dataType='i4')
    if t=='bigint': return dict(dataType='i8')
    if t=='bit': return dict(dataType='bool')
    if t=='date': return dict(dataType='dbDate')
    if t=='datetime2': return dict(dataType='dbTimeStamp2', scale=a or '7')
    if t=='decimal': return dict(dataType='numeric', precision=a, scale=b or '0')
    if t=='nvarchar': return dict(dataType='wstr', length=a)
    raise ValueError(t)
def attrs(d): return ' '.join(f'{k}="{v}"' for k,v in d.items())

# ---------- builders ----------
def sqltask(ref, name, stmt, results=None, desc=''):
    rb=''
    rtype='ResultSetType_None'
    if results:
        rtype='ResultSetType_SingleRow'
        rb=''.join(f'\n          <SQLTask:ResultBinding SQLTask:ResultName="{r}" SQLTask:DtsVariableName="User::{v}" />' for r,v in results)
    return f'''
      <DTS:Executable DTS:refId="{ref}" DTS:CreationName="Microsoft.ExecuteSQLTask" DTS:Description="{X(desc or 'Execute SQL Task')}" DTS:DTSID="{gid(ref)}" DTS:ExecutableType="Microsoft.ExecuteSQLTask" DTS:LocaleID="-1" DTS:ObjectName="{X(name)}" DTS:ThreadHint="0">
        <DTS:Variables />
        <DTS:ObjectData>
          <SQLTask:SqlTaskData SQLTask:Connection="{CM['bi'][1]}" SQLTask:SqlStatementSource="{X(stmt)}" SQLTask:ResultType="{rtype}" xmlns:SQLTask="www.microsoft.com/sqlserver/dts/tasks/sqltask">{rb}
          </SQLTask:SqlTaskData>
        </DTS:ObjectData>
      </DTS:Executable>'''

def coldefs(stage):
    return [(c,ssis_type(t,a,b)) for c,t,a,b in cols[stage]]

def dataflow(ref, name, t, srccols):
    S=f'{ref}\\Source'; D=f'{ref}\\Destination'
    so=f'{S}.Outputs[OLE DB Source Output]'; se=f'{S}.Outputs[OLE DB Source Error Output]'
    di=f'{D}.Inputs[OLE DB Destination Input]'; de=f'{D}.Outputs[OLE DB Destination Error Output]'
    oc=''.join(f'\n                <outputColumn refId="{so}.Columns[{c}]" {attrs(d)} errorOrTruncationOperation="Conversion" errorRowDisposition="FailComponent" externalMetadataColumnId="{so}.ExternalColumns[{c}]" lineageId="{so}.Columns[{c}]" name="{c}" truncationRowDisposition="FailComponent" />' for c,d in srccols)
    ox=''.join(f'\n                <externalMetadataColumn refId="{so}.ExternalColumns[{c}]" {attrs(d)} name="{c}" />' for c,d in srccols)
    ec=lambda base: ''.join(f'\n                <outputColumn refId="{base}.Columns[{c}]" {attrs(d)} lineageId="{base}.Columns[{c}]" name="{c}" />' for c,d in srccols)
    errcols=lambda base: f'''
                <outputColumn refId="{base}.Columns[ErrorCode]" dataType="i4" lineageId="{base}.Columns[ErrorCode]" name="ErrorCode" specialFlags="1" />
                <outputColumn refId="{base}.Columns[ErrorColumn]" dataType="i4" lineageId="{base}.Columns[ErrorColumn]" name="ErrorColumn" specialFlags="2" />'''
    ic=''.join(f'\n                <inputColumn refId="{di}.Columns[{c}]" cachedDataType="{d["dataType"]}" cachedName="{c}" '+' '.join(f'cached{k[0].upper()+k[1:]}="{v}"' for k,v in d.items() if k!='dataType')+f' externalMetadataColumnId="{di}.ExternalColumns[{c}]" lineageId="{so}.Columns[{c}]" />' for c,d in srccols)
    dx=''.join(f'\n                <externalMetadataColumn refId="{di}.ExternalColumns[{c}]" {attrs(d)} name="{c}" />' for c,d in coldefs(t['stage']))
    if t['kind']=='Full':
        access, cmd, cmdvar = 2, t['sql'], ''
    else:
        access, cmd, cmdvar = 3, '', 'User::SrcQuery'
    return f'''
      <DTS:Executable DTS:refId="{ref}" DTS:CreationName="Microsoft.Pipeline" DTS:Description="Data Flow Task" DTS:DTSID="{gid(ref)}" DTS:ExecutableType="Microsoft.Pipeline" DTS:LocaleID="-1" DTS:ObjectName="{X(name)}" DTS:TaskContact="Performs high-performance data extraction, transformation and loading;Microsoft Corporation; Microsoft SQL Server; (C) Microsoft Corporation; All Rights Reserved;http://www.microsoft.com/sql/support/default.asp;1">
        <DTS:Variables />
        <DTS:ObjectData>
          <pipeline version="1">
            <components>
              <component refId="{S}" componentClassID="Microsoft.OLEDBSource" contactInfo="OLE DB Source;Microsoft Corporation; Microsoft SQL Server; (C) Microsoft Corporation; All Rights Reserved; http://www.microsoft.com/sql/support;7" description="OLE DB Source" name="Source" usesDispositions="true" version="7">
                <properties>
                  <property dataType="System.Int32" description="The number of seconds before a command times out.  A value of 0 indicates an infinite time-out." name="CommandTimeout">0</property>
                  <property dataType="System.String" description="Specifies the name of the database object used to open a rowset." name="OpenRowset"></property>
                  <property dataType="System.String" description="Specifies the variable that contains the name of the database object used to open a rowset." name="OpenRowsetVariable"></property>
                  <property dataType="System.String" description="The SQL command to be executed." name="SqlCommand" UITypeEditor="Microsoft.DataTransformationServices.Controls.ModalMultilineStringEditor">{X(cmd)}</property>
                  <property dataType="System.String" description="The variable that contains the SQL command to be executed." name="SqlCommandVariable">{cmdvar}</property>
                  <property dataType="System.Int32" description="Specifies the column code page to use when code page information is unavailable from the data source." name="DefaultCodePage">1252</property>
                  <property dataType="System.Boolean" description="Forces the use of the DefaultCodePage property value when describing character data." name="AlwaysUseDefaultCodePage">false</property>
                  <property dataType="System.Int32" description="Specifies the mode used to access the database." name="AccessMode" typeConverter="AccessMode">{access}</property>
                  <property dataType="System.String" description="The mappings between the parameters in the SQL command and variables." name="ParameterMapping"></property>
                </properties>
                <connections>
                  <connection refId="{S}.Connections[OleDbConnection]" connectionManagerID="{CM['src'][1]}:external" connectionManagerRefId="Project.ConnectionManagers[{CM['src'][0]}]" description="The OLE DB runtime connection used to access the database." name="OleDbConnection" />
                </connections>
                <outputs>
                  <output refId="{so}" name="OLE DB Source Output">
                    <outputColumns>{oc}
                    </outputColumns>
                    <externalMetadataColumns isUsed="True">{ox}
                    </externalMetadataColumns>
                  </output>
                  <output refId="{se}" isErrorOut="true" name="OLE DB Source Error Output">
                    <outputColumns>{ec(se)}{errcols(se)}
                    </outputColumns>
                    <externalMetadataColumns />
                  </output>
                </outputs>
              </component>
              <component refId="{D}" componentClassID="Microsoft.OLEDBDestination" contactInfo="OLE DB Destination;Microsoft Corporation; Microsoft SQL Server; (C) Microsoft Corporation; All Rights Reserved; http://www.microsoft.com/sql/support;4" description="OLE DB Destination" name="Destination" usesDispositions="true" version="4">
                <properties>
                  <property dataType="System.Int32" description="The number of seconds before a command times out.  A value of 0 indicates an infinite time-out." name="CommandTimeout">0</property>
                  <property dataType="System.String" description="Specifies the name of the database object used to open a rowset." name="OpenRowset">[stage].[{t['stage']}]</property>
                  <property dataType="System.String" description="Specifies the variable that contains the name of the database object used to open a rowset." name="OpenRowsetVariable"></property>
                  <property dataType="System.String" description="The SQL command to be executed." name="SqlCommand" UITypeEditor="Microsoft.DataTransformationServices.Controls.ModalMultilineStringEditor"></property>
                  <property dataType="System.Int32" description="Specifies the column code page to use when code page information is unavailable from the data source." name="DefaultCodePage">1252</property>
                  <property dataType="System.Boolean" description="Forces the use of the DefaultCodePage property value when describing character data." name="AlwaysUseDefaultCodePage">false</property>
                  <property dataType="System.Int32" description="Specifies the mode used to access the database." name="AccessMode" typeConverter="AccessMode">3</property>
                  <property dataType="System.Boolean" description="Indicates whether the values supplied for identity columns will be copied to the destination. If false, values for identity columns will be auto-generated at the destination. Applies only if fast load is turned on." name="FastLoadKeepIdentity">false</property>
                  <property dataType="System.Boolean" description="Indicates whether the columns containing null will have null inserted in the destination. If false, columns containing null will have their default values inserted at the destination. Applies only if fast load is turned on." name="FastLoadKeepNulls">false</property>
                  <property dataType="System.String" description="Specifies options to be used with fast load.  Applies only if fast load is turned on." name="FastLoadOptions">TABLOCK,CHECK_CONSTRAINTS</property>
                  <property dataType="System.Int32" description="Specifies when commits are issued during data insertion.  A value of 0 specifies that one commit will be issued at the end of data insertion.  Applies only if fast load is turned on." name="FastLoadMaxInsertCommitSize">2147483647</property>
                </properties>
                <connections>
                  <connection refId="{D}.Connections[OleDbConnection]" connectionManagerID="{CM['bi'][1]}:external" connectionManagerRefId="Project.ConnectionManagers[{CM['bi'][0]}]" description="The OLE DB runtime connection used to access the database." name="OleDbConnection" />
                </connections>
                <inputs>
                  <input refId="{di}" errorOrTruncationOperation="Insert" errorRowDisposition="FailComponent" hasSideEffects="true" name="OLE DB Destination Input">
                    <inputColumns>{ic}
                    </inputColumns>
                    <externalMetadataColumns isUsed="True">{dx}
                    </externalMetadataColumns>
                  </input>
                </inputs>
                <outputs>
                  <output refId="{de}" exclusionGroup="1" isErrorOut="true" name="OLE DB Destination Error Output" synchronousInputId="{di}">
                    <outputColumns>{errcols(de)}
                    </outputColumns>
                    <externalMetadataColumns />
                  </output>
                </outputs>
              </component>
            </components>
            <paths>
              <path refId="{ref}.Paths[OLE DB Source Output]" endId="{di}" name="OLE DB Source Output" startId="{so}" />
            </paths>
          </pipeline>
        </DTS:ObjectData>
      </DTS:Executable>'''

def expr_query(t):
    q=' '.join(l.strip() for l in t['sql'].splitlines())
    q=q.replace('"','\\"')
    lb='\'" + @[User::LowerBound] + "\''; ub='\'" + @[User::UpperBound] + "\''
    q=re.sub(r'@LowerBoundUtc\b',lb,q); q=re.sub(r'@UpperBoundUtc\b',ub,q)
    q=re.sub(r'@LowerBound\b',lb,q); q=re.sub(r'@UpperBound\b',ub,q)
    q=re.sub(r'@LastVehicleTemperatureID\b','" + @[User::LastID] + "',q)
    return '"'+q+'"'

def default_query(t):
    q=' '.join(l.strip() for l in t['sql'].splitlines())
    for v in ['@LowerBoundUtc','@LowerBound']: q=q.replace(v,"'1900-01-01 00:00:00.0000000'")
    for v in ['@UpperBoundUtc','@UpperBound']: q=q.replace(v,"'1900-01-01 00:00:00.0000000'")
    return q.replace('@LastVehicleTemperatureID','0')

def var(ref, name, value, dtype=8, expr=None):
    e=f' DTS:EvaluateAsExpression="True" DTS:Expression="{X(expr)}"' if expr else ''
    return f'''
        <DTS:Variable DTS:CreationName="" DTS:DTSID="{gid(ref+name)}"{e} DTS:IncludeInDebugDump="2345" DTS:Namespace="User" DTS:ObjectName="{name}">
          <DTS:VariableValue DTS:DataType="{dtype}">{X(value)}</DTS:VariableValue>
        </DTS:Variable>'''

def pc(cref, i, frm, to):
    r=f'{cref}.PrecedenceConstraints[Constraint{"" if i==0 else " "+str(i)}]'
    return f'''
        <DTS:PrecedenceConstraint DTS:refId="{r}" DTS:CreationName="" DTS:DTSID="{gid(r)}" DTS:From="{frm}" DTS:LogicalAnd="True" DTS:ObjectName="Constraint{"" if i==0 else " "+str(i)}" DTS:To="{to}" />'''

def container(pkgref, pkgname, t):
    short=t['src'].split('.')[1]
    cref=f'{pkgref}\\{short}'
    b, d, e = f'{cref}\\Begin extract', f'{cref}\\Load stage', f'{cref}\\End extract'
    inc = t['kind']!='Full'
    vars_=''
    results=None
    if inc:
        vars_ = var(cref,'LowerBound','1900-01-01 00:00:00.0000000') + var(cref,'UpperBound','1900-01-01 00:00:00.0000000') + var(cref,'LastID','0') \
              + var(cref,'SrcQuery', default_query(t), 8, expr_query(t))
        results=[('LowerBound','LowerBound'),('UpperBound','UpperBound'),('LastID','LastID')]
    srccols=coldefs(t['stage'])
    srccols=[c for c in srccols if c[0]!='StageLoadBatchID']
    body = sqltask(b,'Begin extract',f"EXEC etl.usp_BeginExtract @SourceTable = N'{t['src']}';",results,
                   'Empty the stage table and read the extraction window') \
         + dataflow(d,'Load stage',t,srccols) \
         + sqltask(e,'End extract',f"EXEC etl.usp_EndExtract @SourceTable = N'{t['src']}', @PackageName = N'{pkgname}';",None,'Log the row count')
    return cref, f'''
    <DTS:Executable DTS:refId="{cref}" DTS:CreationName="STOCK:SEQUENCE" DTS:Description="{X(t['src'])} -&gt; stage.{t['stage']} [{t['kind']}]" DTS:DTSID="{gid(cref)}" DTS:ExecutableType="STOCK:SEQUENCE" DTS:LocaleID="-1" DTS:ObjectName="{short}">
      <DTS:Variables>{vars_}
      </DTS:Variables>
      <DTS:Executables>{body}
      </DTS:Executables>
      <DTS:PrecedenceConstraints>{pc(cref,0,b,d)}{pc(cref,1,d,e)}
      </DTS:PrecedenceConstraints>
    </DTS:Executable>''', (b,d,e)

def edge(eid, x, y, gap):
    return (f'<EdgeLayout Id="{eid}" TopLeft="{x},{y}"><EdgeLayout.Curve><mssgle:Curve StartConnector="{{assembly:Null}}" EndConnector="0,{gap}" Start="0,0" End="0,{gap-7.5}"><mssgle:Curve.Segments><mssgle:SegmentCollection Capacity="5"><mssgle:LineSegment End="0,{gap-7.5}" /></mssgle:SegmentCollection></mssgle:Curve.Segments></mssgle:Curve></EdgeLayout.Curve><EdgeLayout.Labels><EdgeLabelCollection /></EdgeLayout.Labels></EdgeLayout>')

def layout(pkgref, conts):
    # control flow: containers in a grid, 3 per row
    nodes=[]; th=[]
    W,H=260,330
    for i,(cref,(b,d,e)) in enumerate(conts):
        x=20+(i%4)*(W+30); y=20+(i//4)*(H+30)
        nodes.append(f'<NodeLayout Size="200,42" Id="{b}" TopLeft="30,20" />')
        nodes.append(f'<NodeLayout Size="200,42" Id="{d}" TopLeft="30,110" />')
        nodes.append(f'<NodeLayout Size="200,42" Id="{e}" TopLeft="30,200" />')
        nodes.append(edge(f'{cref}.PrecedenceConstraints[Constraint]',130,62,48))
        nodes.append(edge(f'{cref}.PrecedenceConstraints[Constraint 1]',130,152,48))
        nodes.append(f'<ContainerLayout HeaderHeight="43" IsExpanded="True" PanelSize="{W},{H-43}" Size="{W},{H}" Id="{cref}" TopLeft="{x},{y}" />')
        th.append(f'''  <TaskHost design-time-name="{d}">
    <LayoutInfo>
      <GraphLayout Capacity="4" xmlns="clr-namespace:Microsoft.SqlServer.IntegrationServices.Designer.Model.Serialization;assembly=Microsoft.SqlServer.IntegrationServices.Graph" xmlns:mssgle="clr-namespace:Microsoft.SqlServer.Graph.LayoutEngine;assembly=Microsoft.SqlServer.Graph" xmlns:assembly="http://schemas.microsoft.com/winfx/2006/xaml">
        <NodeLayout Size="150,42" Id="{d}\\Source" TopLeft="60,40" />
        <NodeLayout Size="170,42" Id="{d}\\Destination" TopLeft="50,160" />
        {edge(d+'.Paths[OLE DB Source Output]',135,82,78)}
      </GraphLayout>
    </LayoutInfo>
  </TaskHost>''')
    g='\n        '.join(nodes)
    return f'''<?xml version="1.0"?>
<Objects Version="8">
  <Package design-time-name="Package">
    <LayoutInfo>
      <GraphLayout Capacity="64" xmlns="clr-namespace:Microsoft.SqlServer.IntegrationServices.Designer.Model.Serialization;assembly=Microsoft.SqlServer.IntegrationServices.Graph" xmlns:mssgle="clr-namespace:Microsoft.SqlServer.Graph.LayoutEngine;assembly=Microsoft.SqlServer.Graph" xmlns:assembly="http://schemas.microsoft.com/winfx/2006/xaml">
        {g}
      </GraphLayout>
    </LayoutInfo>
  </Package>
{chr(10).join(th)}
</Objects>'''

def package(name, schema):
    pkgref='Package'
    ts=[t for t in tables if t['src'].startswith(schema+'.')]
    conts=[]; xml=''
    for t in ts:
        cref,x,ids=container(pkgref,name,t); conts.append((cref,ids)); xml+=x
    return f'''<?xml version="1.0"?>
<DTS:Executable xmlns:DTS="www.microsoft.com/SqlServer/Dts"
  DTS:refId="Package"
  DTS:CreationDate="12/15/2026 10:00:00 AM"
  DTS:CreationName="Microsoft.Package"
  DTS:CreatorComputerName="DGUARINO-PC"
  DTS:CreatorName="DGUARINO-PC\\daniel"
  DTS:Description="Extract the {schema} tables of WideWorldImporters into stage ({len(ts)} data flows, in parallel)."
  DTS:DTSID="{gid(name)}"
  DTS:ExecutableType="Microsoft.Package"
  DTS:LastModifiedProductVersion="17.0.1016.0"
  DTS:LocaleID="2070"
  DTS:ObjectName="{name}"
  DTS:PackageType="5"
  DTS:ProtectionLevel="0"
  DTS:VersionGUID="{gid(name+'v1')}">
  <DTS:Property
    DTS:Name="PackageFormatVersion">8</DTS:Property>
  <DTS:Variables />
  <DTS:Executables>{xml}
  </DTS:Executables>
  <DTS:DesignTimeProperties><![CDATA[{layout(pkgref,conts)}]]></DTS:DesignTimeProperties>
</DTS:Executable>
''', ts

def conmgr(key, cs):
    n,g=CM[key]
    return f'''<?xml version="1.0"?>
<DTS:ConnectionManager xmlns:DTS="www.microsoft.com/SqlServer/Dts"
  DTS:ObjectName="{n}"
  DTS:DTSID="{g}"
  DTS:CreationName="OLEDB">
  <DTS:ObjectData>
    <DTS:ConnectionManager
      DTS:ConnectRetryCount="1"
      DTS:ConnectRetryInterval="5"
      DTS:ConnectionString="{X(cs)}" />
  </DTS:ObjectData>
</DTS:ConnectionManager>
'''
PROV='MSOLEDBSQL19.1'
open(f'{OUT}/cm_WWI_Source.conmgr','w').write(conmgr('src',f'Data Source=localhost\\SQLEXPRESS;Initial Catalog=WideWorldImporters;Provider={PROV};Integrated Security=SSPI;Application Name=WWI_BI_ETL;Auto Translate=False;Use Encryption for Data=Optional;'))
open(f'{OUT}/cm_WWI_BI.conmgr','w').write(conmgr('bi',f'Data Source=localhost\\DEV;Initial Catalog=WWI_BI;Provider={PROV};Integrated Security=SSPI;Application Name=WWI_BI_ETL;Auto Translate=False;Use Encryption for Data=Optional;'))
PK=[('10_Stage_Application','Application'),('11_Stage_Sales','Sales'),('12_Stage_Purchasing','Purchasing'),('13_Stage_Warehouse','Warehouse')]
for n,s in PK:
    x,ts=package(n,s); open(f'{OUT}/{n}.dtsx','w').write(x); print(n,len(ts))

# ======================= model packages and master =======================
def edge2(eid, x1, y1, x2, y2):
    dx, dy = x2-x1, y2-y1
    return (f'<EdgeLayout Id="{eid}" TopLeft="{x1},{y1}"><EdgeLayout.Curve><mssgle:Curve StartConnector="{{assembly:Null}}" EndConnector="{dx},{dy}" Start="0,0" End="{dx},{dy-7.5}"><mssgle:Curve.Segments><mssgle:SegmentCollection Capacity="5"><mssgle:LineSegment End="{dx},{dy-7.5}" /></mssgle:SegmentCollection></mssgle:Curve.Segments></mssgle:Curve></EdgeLayout.Curve><EdgeLayout.Labels><EdgeLabelCollection /></EdgeLayout.Labels></EdgeLayout>')

def pkgtask(ref, name, pkg):
    return f'''
    <DTS:Executable DTS:refId="{ref}" DTS:CreationName="Microsoft.ExecutePackageTask" DTS:Description="Run {pkg}" DTS:DTSID="{gid(ref)}" DTS:ExecutableType="Microsoft.ExecutePackageTask" DTS:LocaleID="-1" DTS:ObjectName="{X(name)}" DTS:TaskContact="Microsoft Corporation; Microsoft SQL Server; Microsoft Corporation; All Rights Reserved;http://www.microsoft.com/sql/support/default.asp;1">
      <DTS:Variables />
      <DTS:ObjectData>
        <ExecutePackageTask>
          <UseProjectReference>True</UseProjectReference>
          <PackageName>{pkg}.dtsx</PackageName>
        </ExecutePackageTask>
      </DTS:ObjectData>
    </DTS:Executable>'''

def sqltask_p(ref, name, stmt, params=(), results=(), desc=''):
    pb=''.join(f'\n          <SQLTask:ParameterBinding SQLTask:ParameterName="{i}" SQLTask:DtsVariableName="{v}" SQLTask:ParameterDirection="Input" SQLTask:DataType="{t}" SQLTask:ParameterSize="{sz}" />' for i,(v,t,sz) in enumerate(params))
    rb=''.join(f'\n          <SQLTask:ResultBinding SQLTask:ResultName="{r}" SQLTask:DtsVariableName="{v}" />' for r,v in results)
    rt='ResultSetType_SingleRow' if results else 'ResultSetType_None'
    return f'''
    <DTS:Executable DTS:refId="{ref}" DTS:CreationName="Microsoft.ExecuteSQLTask" DTS:Description="{X(desc or name)}" DTS:DTSID="{gid(ref)}" DTS:ExecutableType="Microsoft.ExecuteSQLTask" DTS:LocaleID="-1" DTS:ObjectName="{X(name)}" DTS:ThreadHint="0">
      <DTS:Variables />
      <DTS:ObjectData>
        <SQLTask:SqlTaskData SQLTask:Connection="{CM['bi'][1]}" SQLTask:SqlStatementSource="{X(stmt)}" SQLTask:ResultType="{rt}" xmlns:SQLTask="www.microsoft.com/sqlserver/dts/tasks/sqltask">{pb}{rb}
        </SQLTask:SqlTaskData>
      </DTS:ObjectData>
    </DTS:Executable>'''

def flowpackage(name, desc, tasks, links, variables='', handlers=''):
    """tasks: list of (shortname, xml_builder(ref), x, y); links: (from,to)"""
    W,H=230,42
    pos={}; xml=''; nodes=[]
    for short,build,x,y in tasks:
        ref=f'Package\\{short}'; pos[short]=(x,y); xml+=build(ref)
        nodes.append(f'<NodeLayout Size="{W},{H}" Id="{ref}" TopLeft="{x},{y}" />')
    pcs=''
    for i,(a,b) in enumerate(links):
        cname='Constraint' if i==0 else f'Constraint {i}'
        r=f'Package.PrecedenceConstraints[{cname}]'
        pcs+=f'''
    <DTS:PrecedenceConstraint DTS:refId="{r}" DTS:CreationName="" DTS:DTSID="{gid(name+r)}" DTS:From="Package\\{a}" DTS:LogicalAnd="True" DTS:ObjectName="{cname}" DTS:To="Package\\{b}" />'''
        (x1,y1),(x2,y2)=pos[a],pos[b]
        nodes.append(edge2(r, x1+W/2, y1+H, x2+W/2, y2))
    g='\n        '.join(nodes)
    lay=f'''<?xml version="1.0"?>
<Objects Version="8">
  <Package design-time-name="Package">
    <LayoutInfo>
      <GraphLayout Capacity="32" {NS_ALL}>
        {g}
      </GraphLayout>
    </LayoutInfo>
  </Package>
</Objects>'''
    return f'''<?xml version="1.0"?>
<DTS:Executable xmlns:DTS="www.microsoft.com/SqlServer/Dts"
  DTS:refId="Package"
  DTS:CreationDate="12/15/2026 10:00:00 AM"
  DTS:CreationName="Microsoft.Package"
  DTS:CreatorComputerName="DGUARINO-PC"
  DTS:CreatorName="DGUARINO-PC\\daniel"
  DTS:Description="{X(desc)}"
  DTS:DTSID="{gid(name)}"
  DTS:ExecutableType="Microsoft.Package"
  DTS:LastModifiedProductVersion="17.0.1016.0"
  DTS:LocaleID="2070"
  DTS:ObjectName="{name}"
  DTS:PackageType="5"
  DTS:ProtectionLevel="0"
  DTS:VersionGUID="{gid(name+'v1')}">
  <DTS:Property
    DTS:Name="PackageFormatVersion">8</DTS:Property>
  <DTS:Variables>{variables}
  </DTS:Variables>
  <DTS:Executables>{xml}
  </DTS:Executables>
  <DTS:PrecedenceConstraints>{pcs}
  </DTS:PrecedenceConstraints>{handlers}
  <DTS:DesignTimeProperties><![CDATA[{lay}]]></DTS:DesignTimeProperties>
</DTS:Executable>
'''
NS_ALL='xmlns="clr-namespace:Microsoft.SqlServer.IntegrationServices.Designer.Model.Serialization;assembly=Microsoft.SqlServer.IntegrationServices.Graph" xmlns:mssgle="clr-namespace:Microsoft.SqlServer.Graph.LayoutEngine;assembly=Microsoft.SqlServer.Graph" xmlns:assembly="http://schemas.microsoft.com/winfx/2006/xaml"'
proc=lambda p,d='': (lambda ref: sqltask_p(ref, ref.split('\\')[-1], f'EXEC etl.{p};', desc=d))

MODEL={
 '20_Dim_Static':('Calendar and time dimensions.',[('DimDate and DimTime',proc('usp_LoadDimStatic'),40,40)],[]),
 '21_Dim_Reference':('SCD1 dimensions.',[('SCD1 dimensions',proc('usp_LoadDimReference','City, Employee, methods, types, package types, stock groups, deals, sensors'),40,40)],[]),
 '22_Dim_History':('SCD2 dimensions and the stock group bridge.',[('SCD2 dimensions and bridge',proc('usp_LoadDimHistory','Customer, StockItem, Supplier versions + BridgeStockItemGroup'),40,40)],[]),
 '30_Fact_Transaction':('Transaction facts, loaded in parallel.',[
    ('FactSale',proc('usp_LoadFactSale'),40,40),('FactOrderLine',proc('usp_LoadFactOrderLine'),300,40),('FactCustomerTransaction',proc('usp_LoadFactCustomerTransaction'),560,40),
    ('FactPurchaseLine',proc('usp_LoadFactPurchaseLine'),40,140),('FactSupplierTransaction',proc('usp_LoadFactSupplierTransaction'),300,140),('FactStockMovement',proc('usp_LoadFactStockMovement'),560,140)],[]),
 '31_Fact_Accumulating':('Order fulfilment accumulating snapshot.',[('FactOrderFulfilment',proc('usp_LoadFactOrderFulfilment'),40,40)],[]),
 '32_Fact_Snapshot':('Periodic snapshots, loaded in parallel.',[
    ('FactCustomerBalanceDaily',proc('usp_LoadFactCustomerBalanceDaily'),40,40),('FactStockDaily',proc('usp_LoadFactStockDaily'),300,40),('FactTemperatureHourly',proc('usp_LoadFactTemperatureHourly'),560,40)],[]),
 '40_Semantic_Prep':('KPI targets per year for the Power BI semantic model.',[('KpiTarget',proc('usp_LoadKpiTarget'),40,40)],[]),
 '90_Validate':('Reconciliation and data quality checks; fails the batch on a FAIL rule.',[('Validate',proc('usp_Validate'),40,40)],[]),
}
for n,(d,t,l) in MODEL.items():
    open(f'{OUT}/{n}.dtsx','w').write(flowpackage(n,d,t,l))

# master
mvars=f'''
    <DTS:Variable DTS:CreationName="" DTS:DTSID="{gid('m_lbid')}" DTS:IncludeInDebugDump="6789" DTS:Namespace="User" DTS:ObjectName="LoadBatchID">
      <DTS:VariableValue DTS:DataType="3">0</DTS:VariableValue>
    </DTS:Variable>'''
mt=[('Start batch',lambda r: sqltask_p(r,'Start batch','EXEC etl.usp_StartBatch @LoadMode = ?;',[('$Project::pLoadMode',129,11)],[('LoadBatchID','User::LoadBatchID')],'Open the batch and freeze the upper bounds'),400,20)]
for i,(p,s) in enumerate([('10_Stage_Application','Stage Application'),('11_Stage_Sales','Stage Sales'),('12_Stage_Purchasing','Stage Purchasing'),('13_Stage_Warehouse','Stage Warehouse')]):
    mt.append((s,(lambda p,s: lambda r: pkgtask(r,s,p))(p,s),20+i*260,120))
seq=[('20 Dim Static','20_Dim_Static',400,220),('21 Dim Reference','21_Dim_Reference',400,300),('22 Dim History','22_Dim_History',400,380),('30 Fact Transaction','30_Fact_Transaction',400,460)]
for s,p,x,y in seq: mt.append((s,(lambda p,s: lambda r: pkgtask(r,s,p))(p,s),x,y))
mt+= [('31 Fact Accumulating',lambda r: pkgtask(r,'31 Fact Accumulating','31_Fact_Accumulating'),270,560),
      ('32 Fact Snapshot',lambda r: pkgtask(r,'32 Fact Snapshot','32_Fact_Snapshot'),530,560),
      ('40 Semantic Prep',lambda r: pkgtask(r,'40 Semantic Prep','40_Semantic_Prep'),400,660),
      ('90 Validate',lambda r: pkgtask(r,'90 Validate','90_Validate'),400,760),
      ('End batch',lambda r: sqltask_p(r,'End batch','EXEC etl.usp_EndBatch;',desc='Move the watermarks and mark the batch Succeeded'),400,860)]
ml=[('Start batch',s) for s in ['Stage Application','Stage Sales','Stage Purchasing','Stage Warehouse']]
ml+=[(s,'20 Dim Static') for s in ['Stage Application','Stage Sales','Stage Purchasing','Stage Warehouse']]
ml+=[('20 Dim Static','21 Dim Reference'),('21 Dim Reference','22 Dim History'),('22 Dim History','30 Fact Transaction'),
     ('30 Fact Transaction','31 Fact Accumulating'),('30 Fact Transaction','32 Fact Snapshot'),
     ('31 Fact Accumulating','40 Semantic Prep'),('32 Fact Snapshot','40 Semantic Prep'),
     ('40 Semantic Prep','90 Validate'),('90 Validate','End batch')]
eh_ref='Package.EventHandlers[OnError]'
handlers=f'''
  <DTS:EventHandlers>
    <DTS:EventHandler DTS:refId="{eh_ref}" DTS:CreationName="OnError" DTS:DTSID="{gid('m_onerror')}" DTS:EventID="0" DTS:EventName="OnError" DTS:LocaleID="-1">
      <DTS:Variables>
        <DTS:Variable DTS:CreationName="" DTS:Description="The propagate property of the event" DTS:DTSID="{gid('m_prop')}" DTS:IncludeInDebugDump="6789" DTS:Namespace="System" DTS:ObjectName="Propagate">
          <DTS:VariableValue DTS:DataType="11">-1</DTS:VariableValue>
        </DTS:Variable>
      </DTS:Variables>
      <DTS:Executables>{sqltask_p(eh_ref+chr(92)+'Fail batch','Fail batch','EXEC etl.usp_FailBatch @ErrorMessage = ?;',[('System::ErrorDescription',130,4000)],desc='Mark the running batch Failed; watermarks stay where they were')}
      </DTS:Executables>
    </DTS:EventHandler>
  </DTS:EventHandlers>'''
open(f'{OUT}/00_Master.dtsx','w').write(flowpackage('00_Master','Runs the whole WWI_BI pipeline: start batch, 4 stage packages in parallel, dimensions, facts, KPI targets, validation, end batch.',mt,ml,mvars,handlers))

params=f'''<?xml version="1.0"?>
<SSIS:Parameters xmlns:SSIS="www.microsoft.com/SqlServer/SSIS">
  <SSIS:Parameter SSIS:Name="pLoadMode">
    <SSIS:Properties>
      <SSIS:Property SSIS:Name="ID">{gid('p_loadmode')}</SSIS:Property>
      <SSIS:Property SSIS:Name="CreationName"></SSIS:Property>
      <SSIS:Property SSIS:Name="Description">Full (first load or complete reload) or Incremental (daily run)</SSIS:Property>
      <SSIS:Property SSIS:Name="IncludeInDebugDump">0</SSIS:Property>
      <SSIS:Property SSIS:Name="Required">0</SSIS:Property>
      <SSIS:Property SSIS:Name="Sensitive">0</SSIS:Property>
      <SSIS:Property SSIS:Name="Value">Incremental</SSIS:Property>
      <SSIS:Property SSIS:Name="DataType">18</SSIS:Property>
    </SSIS:Properties>
  </SSIS:Parameter>
</SSIS:Parameters>'''
open(f'{OUT}/Project.params','w',encoding='utf-8-sig').write(params)
print('model+master ok')
