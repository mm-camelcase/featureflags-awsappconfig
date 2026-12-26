.PHONY: check

# The one check command. It needs terraform and javac on the PATH.
# It uses no network and no AWS account, and it writes no files.
#
# The files in infra/ and impl/ are excerpts. They cannot be validated or
# compiled here: the variables, modules, classes and libraries they refer to
# are not in this repo. So this checks what can be checked.
#
# 1. infra/: Terraform format. This also fails on a Terraform syntax error.
#    It does not run init, validate, plan or apply.
# 2. impl/: Java syntax only. The two -XD options tell javac to stop after
#    parsing. They are javac internals, not a documented interface. If a JDK
#    stops honouring them, javac goes on to compile and this step fails.
check:
	terraform fmt -check -diff -recursive infra
	javac -XDshould-stop.ifNoError=PARSE -XDshould-stop.ifError=PARSE impl/*.java
